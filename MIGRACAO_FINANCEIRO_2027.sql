
-- Lexus System: ledger financeiro transacional e suporte 2027+
create table if not exists public.recebimentos_movimentos (
  id uuid primary key default gen_random_uuid(),
  pedido_id text not null references public.pedidos(id) on update cascade on delete restrict,
  recebimento_id uuid null references public.recebimentos(id) on update cascade on delete restrict,
  competencia text not null check (competencia ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  valor numeric(14,2) not null check (valor > 0),
  recebido_em date not null,
  observacao text not null default '',
  status text not null default 'ativo' check (status in ('ativo','estornado')),
  idempotency_key text not null unique,
  created_by uuid null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  updated_by uuid null references auth.users(id),
  updated_at timestamptz not null default now(),
  estornado_por uuid null references auth.users(id),
  estornado_em timestamptz null,
  motivo_estorno text null
);

create index if not exists recebimentos_movimentos_pedido_idx
  on public.recebimentos_movimentos(pedido_id, competencia, status);
create index if not exists recebimentos_movimentos_data_idx
  on public.recebimentos_movimentos(recebido_em, status);
create index if not exists recebimentos_movimentos_recebimento_idx
  on public.recebimentos_movimentos(recebimento_id);

alter table public.recebimentos_movimentos enable row level security;

drop policy if exists recebimentos_movimentos_read on public.recebimentos_movimentos;
create policy recebimentos_movimentos_read
on public.recebimentos_movimentos for select
to authenticated
using (true);

drop policy if exists recebimentos_movimentos_write on public.recebimentos_movimentos;
create policy recebimentos_movimentos_write
on public.recebimentos_movimentos for all
to authenticated
using (private.current_app_role() = any(array['admin','financeiro','vendedor']))
with check (private.current_app_role() = any(array['admin','financeiro','vendedor']));

grant select,insert,update on public.recebimentos_movimentos to authenticated;
revoke all on public.recebimentos_movimentos from anon;

do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
    where conrelid='public.pedidos'::regclass
      and contype='c'
      and pg_get_constraintdef(oid) ilike '%status_comissao%'
  loop
    execute format('alter table public.pedidos drop constraint %I',c.conname);
  end loop;
end $$;

alter table public.pedidos
  add constraint pedidos_status_comissao_check
  check (status_comissao in ('prevista','confirmada','parcialmente_recebida','vencida','recebida','conciliada'));

create or replace function public.lexus_sync_comissao_pedido(p_pedido_id text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_pedido public.pedidos%rowtype;
  v_total numeric(14,2);
  v_comp text;
  v_status text;
  v_rec_id uuid;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro','vendedor']) then
    raise exception 'Perfil sem permissão financeira';
  end if;

  select * into v_pedido from public.pedidos where id=p_pedido_id for update;
  if not found then raise exception 'Pedido % não encontrado',p_pedido_id; end if;

  v_comp=coalesce(to_char(v_pedido.competencia_comissao,'YYYY-MM'),nullif(v_pedido.mes_com,''));
  select coalesce(sum(valor),0) into v_total
  from public.recebimentos_movimentos
  where pedido_id=p_pedido_id and status='ativo';

  v_status=case
    when v_total<=0 then case when v_pedido.status_comissao='vencida' then 'vencida' else 'prevista' end
    when v_total < coalesce(v_pedido.valor_comissao,0) then 'parcialmente_recebida'
    when v_total >= coalesce(v_pedido.valor_comissao,0) then 'recebida'
    else 'confirmada' end;

  update public.pedidos
     set valor_recebido=round(v_total,2),
         recebido_em=(select max(recebido_em) from public.recebimentos_movimentos where pedido_id=p_pedido_id and status='ativo'),
         status_comissao=v_status,
         updated_by=auth.uid()
   where id=p_pedido_id;

  if v_comp is not null and v_comp ~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then
    insert into public.recebimentos(pedido_id,representada_id,competencia,valor_previsto,valor_recebido,recebido_em,status,observacao,updated_at)
    values(p_pedido_id,v_pedido.fid::text,v_comp,coalesce(v_pedido.valor_comissao,0),round(v_total,2),
      (select max(recebido_em) from public.recebimentos_movimentos where pedido_id=p_pedido_id and status='ativo'),
      case when v_total<=0 then 'pendente' when v_total<coalesce(v_pedido.valor_comissao,0) then 'parcial' else 'recebido' end,
      'Consolidado automaticamente pelo histórico financeiro',now())
    on conflict(pedido_id,competencia) do update set
      representada_id=excluded.representada_id,
      valor_previsto=excluded.valor_previsto,
      valor_recebido=excluded.valor_recebido,
      recebido_em=excluded.recebido_em,
      status=excluded.status,
      updated_at=now()
    returning id into v_rec_id;

    update public.recebimentos_movimentos
       set recebimento_id=v_rec_id
     where pedido_id=p_pedido_id and competencia=v_comp and recebimento_id is null;
  end if;

  return jsonb_build_object('pedido_id',p_pedido_id,'valor_previsto',coalesce(v_pedido.valor_comissao,0),'valor_recebido',round(v_total,2),'status',v_status);
end;
$$;

create or replace function public.registrar_recebimentos_comissao(
  p_itens jsonb,
  p_recebido_em date,
  p_observacao text default '',
  p_chave_lote text default null
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_item jsonb;
  v_pedido public.pedidos%rowtype;
  v_pedido_id text;
  v_comp text;
  v_valor numeric(14,2);
  v_key text;
  v_inseridos int:=0;
  v_ignorados int:=0;
  v_resultados jsonb:='[]'::jsonb;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro','vendedor']) then raise exception 'Perfil sem permissão financeira'; end if;
  if p_recebido_em is null then raise exception 'Informe a data efetiva do recebimento'; end if;
  if p_itens is null or jsonb_typeof(p_itens)<>'array' or jsonb_array_length(p_itens)=0 then raise exception 'Selecione ao menos um pedido'; end if;

  for v_item in select value from jsonb_array_elements(p_itens)
  loop
    v_pedido_id=nullif(trim(v_item->>'pedido_id'),'');
    v_valor=round(coalesce((v_item->>'valor')::numeric,0),2);
    if v_pedido_id is null or v_valor<=0 then raise exception 'Pedido e valor positivo são obrigatórios'; end if;

    select * into v_pedido from public.pedidos where id=v_pedido_id for update;
    if not found or v_pedido.deleted_at is not null or v_pedido.status='cancelado' then raise exception 'Pedido % inválido, cancelado ou excluído',v_pedido_id; end if;
    v_comp=coalesce(to_char(v_pedido.competencia_comissao,'YYYY-MM'),nullif(v_pedido.mes_com,''));
    if v_comp is null or v_comp !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then raise exception 'Pedido % sem competência válida',v_pedido_id; end if;

    v_key=coalesce(nullif(p_chave_lote,''),gen_random_uuid()::text)||':'||v_pedido_id;
    insert into public.recebimentos_movimentos(pedido_id,competencia,valor,recebido_em,observacao,idempotency_key,created_by)
    values(v_pedido_id,v_comp,v_valor,p_recebido_em,coalesce(p_observacao,''),v_key,auth.uid())
    on conflict(idempotency_key) do nothing;
    if found then v_inseridos=v_inseridos+1; else v_ignorados=v_ignorados+1; end if;
    v_resultados=v_resultados||jsonb_build_array(public.lexus_sync_comissao_pedido(v_pedido_id));
  end loop;

  return jsonb_build_object('inseridos',v_inseridos,'ignorados',v_ignorados,'itens',v_resultados);
end;
$$;

create or replace function public.editar_recebimento_comissao(
  p_movimento_id uuid,
  p_valor numeric,
  p_recebido_em date,
  p_observacao text default ''
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare v_pid text;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro']) then raise exception 'Somente administrador ou financeiro pode editar recebimentos'; end if;
  if p_valor is null or p_valor<=0 or p_recebido_em is null then raise exception 'Valor positivo e data são obrigatórios'; end if;
  update public.recebimentos_movimentos set valor=round(p_valor,2),recebido_em=p_recebido_em,observacao=coalesce(p_observacao,''),updated_by=auth.uid(),updated_at=now()
   where id=p_movimento_id and status='ativo' returning pedido_id into v_pid;
  if v_pid is null then raise exception 'Recebimento ativo não encontrado'; end if;
  return public.lexus_sync_comissao_pedido(v_pid);
end;
$$;

create or replace function public.estornar_recebimento_comissao(
  p_movimento_id uuid,
  p_motivo text
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare v_pid text;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro']) then raise exception 'Somente administrador ou financeiro pode estornar recebimentos'; end if;
  if length(trim(coalesce(p_motivo,'')))<3 then raise exception 'Informe o motivo do estorno'; end if;
  update public.recebimentos_movimentos set status='estornado',estornado_por=auth.uid(),estornado_em=now(),motivo_estorno=trim(p_motivo),updated_by=auth.uid(),updated_at=now()
   where id=p_movimento_id and status='ativo' returning pedido_id into v_pid;
  if v_pid is null then raise exception 'Recebimento ativo não encontrado'; end if;
  return public.lexus_sync_comissao_pedido(v_pid);
end;
$$;

create or replace function public.corrigir_competencia_comissao(
  p_pedido_id text,
  p_competencia text,
  p_motivo text
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare v_ativos int; v_data date;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro']) then raise exception 'Somente administrador ou financeiro pode corrigir competência'; end if;
  if p_competencia !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then raise exception 'Competência inválida'; end if;
  if length(trim(coalesce(p_motivo,'')))<3 then raise exception 'Informe o motivo da correção'; end if;
  select count(*) into v_ativos from public.recebimentos_movimentos where pedido_id=p_pedido_id and status='ativo';
  if v_ativos>0 then raise exception 'Estorne os recebimentos ativos antes de corrigir a competência'; end if;
  v_data=(p_competencia||'-01')::date;
  update public.pedidos set competencia_comissao=v_data,mes_com=case extract(month from v_data)::int
    when 1 then 'Janeiro' when 2 then 'Fevereiro' when 3 then 'Março' when 4 then 'Abril'
    when 5 then 'Maio' when 6 then 'Junho' when 7 then 'Julho' when 8 then 'Agosto'
    when 9 then 'Setembro' when 10 then 'Outubro' when 11 then 'Novembro' else 'Dezembro' end,
    obs=concat_ws(' | ',nullif(obs,''),'Competência corrigida para '||p_competencia||': '||trim(p_motivo)),
    updated_by=auth.uid()
  where id=p_pedido_id;
  if not found then raise exception 'Pedido não encontrado'; end if;
  return public.lexus_sync_comissao_pedido(p_pedido_id);
end;
$$;

create or replace function public.fechar_competencia_financeira(p_competencia text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare v_prev numeric; v_rec numeric; v_ped int; v_mov int; v_res jsonb;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if private.current_app_role() <> all(array['admin','financeiro']) then raise exception 'Somente administrador ou financeiro pode fechar competência'; end if;
  if p_competencia !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then raise exception 'Competência inválida'; end if;
  select coalesce(sum(valor_comissao),0),count(*) into v_prev,v_ped from public.pedidos
   where deleted_at is null and status<>'cancelado' and to_char(competencia_comissao,'YYYY-MM')=p_competencia;
  select coalesce(sum(valor),0),count(*) into v_rec,v_mov from public.recebimentos_movimentos
   where status='ativo' and competencia=p_competencia;
  v_res=jsonb_build_object('previsto',round(v_prev,2),'recebido',round(v_rec,2),'pendente',round(v_prev-v_rec,2),'pedidos',v_ped,'movimentos',v_mov,'gerado_em',now());
  insert into public.fechamentos(competencia,fechado_por,resumo) values(p_competencia,auth.uid(),v_res)
  on conflict(competencia) do update set fechado_em=now(),fechado_por=auth.uid(),resumo=excluded.resumo;
  update public.pedidos set status_comissao='conciliada',updated_by=auth.uid()
   where deleted_at is null and status<>'cancelado' and to_char(competencia_comissao,'YYYY-MM')=p_competencia
     and valor_recebido>=valor_comissao and valor_comissao>0;
  return v_res;
end;
$$;

revoke execute on function public.lexus_sync_comissao_pedido(text) from public,anon;
revoke execute on function public.registrar_recebimentos_comissao(jsonb,date,text,text) from public,anon;
revoke execute on function public.editar_recebimento_comissao(uuid,numeric,date,text) from public,anon;
revoke execute on function public.estornar_recebimento_comissao(uuid,text) from public,anon;
revoke execute on function public.corrigir_competencia_comissao(text,text,text) from public,anon;
revoke execute on function public.fechar_competencia_financeira(text) from public,anon;
grant execute on function public.lexus_sync_comissao_pedido(text) to authenticated;
grant execute on function public.registrar_recebimentos_comissao(jsonb,date,text,text) to authenticated;
grant execute on function public.editar_recebimento_comissao(uuid,numeric,date,text) to authenticated;
grant execute on function public.estornar_recebimento_comissao(uuid,text) to authenticated;
grant execute on function public.corrigir_competencia_comissao(text,text,text) to authenticated;
grant execute on function public.fechar_competencia_financeira(text) to authenticated;

insert into public.recebimentos_movimentos(pedido_id,recebimento_id,competencia,valor,recebido_em,observacao,status,idempotency_key,created_by,created_at)
select r.pedido_id,r.id,r.competencia,r.valor_recebido,coalesce(r.recebido_em,r.created_at::date),
       concat_ws(' | ',nullif(r.observacao,''),'Histórico migrado sem alteração de valor'),
       'ativo','legacy:'||r.id::text,r.created_by,r.created_at
from public.recebimentos r
join public.pedidos p on p.id=r.pedido_id
where r.valor_recebido>0 and r.status<>'cancelado'
on conflict(idempotency_key) do nothing;

drop trigger if exists trg_audit_recebimentos_movimentos on public.recebimentos_movimentos;
create trigger trg_audit_recebimentos_movimentos
after insert or update or delete on public.recebimentos_movimentos
for each row execute function public.audit_row();

notify pgrst,'reload schema';

-- Hardening RLS e índices de auditoria

drop policy if exists recebimentos_movimentos_write on public.recebimentos_movimentos;
drop policy if exists recebimentos_movimentos_insert on public.recebimentos_movimentos;
drop policy if exists recebimentos_movimentos_update on public.recebimentos_movimentos;
drop policy if exists recebimentos_movimentos_delete on public.recebimentos_movimentos;

create policy recebimentos_movimentos_insert
on public.recebimentos_movimentos for insert to authenticated
with check (private.current_app_role() = any(array['admin','financeiro','vendedor']));

create policy recebimentos_movimentos_update
on public.recebimentos_movimentos for update to authenticated
using (private.current_app_role() = any(array['admin','financeiro','vendedor']))
with check (private.current_app_role() = any(array['admin','financeiro','vendedor']));

create policy recebimentos_movimentos_delete
on public.recebimentos_movimentos for delete to authenticated
using (private.current_app_role() = any(array['admin','financeiro']));

create index if not exists recebimentos_movimentos_created_by_idx on public.recebimentos_movimentos(created_by);
create index if not exists recebimentos_movimentos_updated_by_idx on public.recebimentos_movimentos(updated_by);
create index if not exists recebimentos_movimentos_estornado_por_idx on public.recebimentos_movimentos(estornado_por);
