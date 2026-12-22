-- 16_reintegro_vinculado.sql
-- Reintegros vinculados a un gasto. Un ingreso puede apuntar al gasto que reintegra
-- (transactions.refund_of). El gasto cuenta NETO (monto - reintegros) y el ingreso
-- vinculado no cuenta como ingreso. Los saldos de las cuentas no cambian.
--
-- ANTES: bajá un backup desde la app (Config).
-- ROLLBACK (si hiciera falta):
--   drop trigger if exists trg_refund_of_check on public.transactions;
--   drop function if exists public.trg_refund_of_check();
--   alter table public.transactions drop column if exists refund_of;
-- Es idempotente: se puede correr dos veces.

alter table public.transactions
  add column if not exists refund_of uuid references public.transactions(id) on delete set null;

create index if not exists transactions_refund_of_idx on public.transactions (refund_of) where refund_of is not null;

create or replace function public.trg_refund_of_check() returns trigger
language plpgsql set search_path = public as $$
declare g public.transactions%rowtype; v_otros numeric; v_vinc numeric;
begin
  -- 1) Si esta fila es un reintegro: debe apuntar a un gasto propio en pesos
  if new.refund_of is not null then
    if new.kind <> 'ingreso' then raise exception 'Solo un ingreso puede ser reintegro de un gasto'; end if;
    if new.refund_of = new.id then raise exception 'Un movimiento no puede reintegrarse a sí mismo'; end if;
    select * into g from public.transactions where id = new.refund_of;
    if not found then raise exception 'El gasto que se reintegra no existe'; end if;
    if g.kind <> 'gasto' then raise exception 'El reintegro tiene que apuntar a un gasto'; end if;
    if g.workspace_id <> new.workspace_id then raise exception 'El gasto es de otro espacio de trabajo'; end if;
    if g.reimbursable_by is not null then raise exception 'Ese gasto ya está marcado «a reintegrar» completo: no se vincula parcialmente'; end if;
    if new.currency <> 'ARS' or g.currency <> 'ARS' then raise exception 'Los reintegros vinculados son solo en pesos'; end if;
    select coalesce(sum(amount), 0) into v_otros from public.transactions where refund_of = new.refund_of and id <> new.id;
    if v_otros + new.amount > g.amount + 0.004 then
      raise exception 'Los reintegros (%) superan el gasto (%)', v_otros + new.amount, g.amount;
    end if;
  end if;
  -- 2) Si esta fila es un gasto con reintegros: no puede quedar por debajo de lo reintegrado
  if tg_op = 'UPDATE' and new.kind = 'gasto' then
    select coalesce(sum(amount), 0) into v_vinc from public.transactions where refund_of = new.id;
    if v_vinc > 0 and (new.currency <> 'ARS' or new.amount + 0.004 < v_vinc or new.reimbursable_by is not null) then
      raise exception 'Este gasto tiene % reintegrados: no se puede bajar el monto por debajo de eso ni cambiarlo de moneda', v_vinc;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_refund_of_check on public.transactions;
create trigger trg_refund_of_check before insert or update on public.transactions
  for each row execute function public.trg_refund_of_check();
