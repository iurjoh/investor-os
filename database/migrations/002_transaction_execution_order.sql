-- 002: ordem de execução explícita, igual à que o motor de cálculo já exige.
-- Regra do contrato (docs/financial-contract-fixes.md e src/investor_os/portfolio.py):
-- um id identifica um recibo, nunca a ordem de execução. Vários negócios do mesmo
-- ativo no mesmo dia exigem `sequence` explícita, única e não negativa; sem isso o
-- cálculo falha fechado em vez de inferir ordem.
-- A vista v_holdings de 001 ordenava por created_at e id, o que produzia custo
-- errado depois de venda parcial no mesmo dia, sem nenhum aviso.
-- Nada é apagado: a vista é recriada e as linhas de transações não mudam.

alter table transactions add column if not exists sequence bigint;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'transactions_sequence_chk') then
    alter table transactions add constraint transactions_sequence_chk
      check (sequence is null or (sequence >= 0 and sequence <= 9007199254740991));
  end if;
end $$;

comment on column transactions.sequence is
  'Ordem de execucao explicita dentro do dia para o mesmo ativo. Nula apenas quando o dia tem um unico negocio daquele ativo. O id nunca estabelece ordem.';

-- Duas linhas do mesmo ativo/dia não podem repetir a mesma sequence.
-- Várias linhas com sequence nula continuam possíveis; a vista marca o caso como ambíguo.
create unique index if not exists transactions_execution_order_uidx
  on transactions (portfolio_id, asset_id, transaction_date, sequence);

drop view if exists v_holdings;

create view v_holdings as
with recursive ordered as (
  select t.*,
    row_number() over (
      partition by portfolio_id, asset_id
      order by transaction_date, sequence nulls last, created_at, id
    ) as rn,
    count(*) over (partition by portfolio_id, asset_id, transaction_date) as same_day_rows,
    count(sequence) over (partition by portfolio_id, asset_id, transaction_date) as same_day_sequenced
  from transactions t
  where transaction_type in ('buy', 'sell')
), ambiguous as (
  select distinct portfolio_id, asset_id
  from ordered
  where same_day_rows > 1 and same_day_sequenced < same_day_rows
), running as (
  select
    o.portfolio_id, o.asset_id, o.rn, o.transaction_type,
    case when o.transaction_type = 'buy' then o.quantity else -o.quantity end as quantity,
    case when o.transaction_type = 'buy'
      then (o.gross_amount + o.fees + o.tax) * o.fx_rate
      else 0::numeric
    end as cost_basis_base
  from ordered o
  where o.rn = 1

  union all

  select
    o.portfolio_id, o.asset_id, o.rn, o.transaction_type,
    r.quantity + case when o.transaction_type = 'buy' then o.quantity else -o.quantity end,
    case
      when o.transaction_type = 'buy' then
        r.cost_basis_base + (o.gross_amount + o.fees + o.tax) * o.fx_rate
      when o.quantity = r.quantity then 0::numeric
      else r.cost_basis_base - o.quantity * (r.cost_basis_base / nullif(r.quantity, 0))
    end
  from running r
  join ordered o
    on o.portfolio_id = r.portfolio_id
   and o.asset_id = r.asset_id
   and o.rn = r.rn + 1
), latest as (
  select *, row_number() over (
    partition by portfolio_id, asset_id order by rn desc
  ) as latest_rn
  from running
)
select
  l.portfolio_id,
  l.asset_id,
  -- Sem ordem explícita no dia, nenhum número é publicado: quantidade e custo ficam nulos.
  case when a.portfolio_id is null then l.quantity end as quantity,
  case when a.portfolio_id is null then l.cost_basis_base end as cost_basis_base,
  case when a.portfolio_id is null
    then l.cost_basis_base / nullif(l.quantity, 0)
  end as average_cost_base,
  case
    when l.quantity < 0 then 'ERROR_OVERSELL'
    when a.portfolio_id is not null then 'AMBIGUOUS_ORDER'
    else 'OK'
  end as data_quality_status
from latest l
left join ambiguous a
  on a.portfolio_id = l.portfolio_id
 and a.asset_id = l.asset_id
where l.latest_rn = 1;
