-- =============================================================================
-- Le Peintre Pardier ERP — 09 · Factures hors vente : sortie de stock
-- Mise à jour autonome (déjà incluse dans 01_schema.sql et 02_functions.sql) :
-- à exécuter seule dans l'éditeur SQL de Supabase. Ré-exécutable sans risque.
-- =============================================================================

alter table public.invoices add column if not exists stock_moved boolean not null default false;

-- Facture hors vente (saisie directe, proforma convertie) → stock de sa boutique.
-- Émise : ses produits sortent du stock (refusée si le stock est insuffisant).
-- Modifiée, annulée ou supprimée : seuls les écarts sont répercutés. Les factures d'une vente
-- n'y touchent pas : la vente porte déjà le stock.
create or replace function app.invoice_stock_lines(p_items jsonb)
returns table (product_id text, quantity integer)
language sql stable set search_path = '' as $$
  select i ->> 'productId', sum((i ->> 'quantity')::numeric)::integer
  from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
  where coalesce(i ->> 'productId', '') <> ''
    and exists (select 1 from public.products p where p.id = i ->> 'productId')
  group by 1
$$;

-- Date d'un document + heure de saisie : les mouvements de stock suivent la date choisie
create or replace function app.at_date(p_date date) returns timestamp
language sql stable set search_path = '' as $$
  select coalesce(p_date, (now() at time zone 'Africa/Douala')::date) + (now() at time zone 'Africa/Douala')::time
$$;

-- Ancienne signature (sans date)
drop function if exists app.move_invoice_stock(text, jsonb, text, jsonb, text, text);
create or replace function app.move_invoice_stock(
  p_number text, p_old_items jsonb, p_old_location text, p_new_items jsonb, p_new_location text, p_reason text, p_date date default null)
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  -- Retours d'abord, pour qu'une correction de quantité ne bute pas sur le contrôle de stock
  for r in
    select coalesce(o.product_id, n.product_id) as product_id,
           coalesce(o.quantity, 0) as old_qty, coalesce(n.quantity, 0) as new_qty
    from app.invoice_stock_lines(p_old_items) o
    full join app.invoice_stock_lines(p_new_items) n on n.product_id = o.product_id
    order by 1
  loop
    if p_old_location is distinct from p_new_location then
      if r.old_qty > 0 then
        insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, date)
        values (r.product_id, 'entree', r.old_qty, p_old_location, p_reason, p_number, app.at_date(p_date));
      end if;
    elsif r.old_qty > r.new_qty then
      insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, date)
      values (r.product_id, 'entree', r.old_qty - r.new_qty, p_old_location, p_reason, p_number, app.at_date(p_date));
    end if;
  end loop;
  for r in
    select coalesce(o.product_id, n.product_id) as product_id,
           coalesce(o.quantity, 0) as old_qty, coalesce(n.quantity, 0) as new_qty
    from app.invoice_stock_lines(p_old_items) o
    full join app.invoice_stock_lines(p_new_items) n on n.product_id = o.product_id
    order by 1
  loop
    if p_old_location is distinct from p_new_location then
      if r.new_qty > 0 then
        insert into public.stock_movements (product_id, type, quantity, from_location_id, reason, reference, date)
        values (r.product_id, 'sortie', r.new_qty, p_new_location, p_reason, p_number, app.at_date(p_date));
      end if;
    elsif r.new_qty > r.old_qty then
      insert into public.stock_movements (product_id, type, quantity, from_location_id, reason, reference, date)
      values (r.product_id, 'sortie', r.new_qty - r.old_qty, p_new_location, p_reason, p_number, app.at_date(p_date));
    end if;
  end loop;
end;
$$;

create or replace function app.on_invoice_stock() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_moves boolean;
begin
  if (select auth.uid()) is null then return new; end if;
  if tg_op = 'UPDATE' then
    new.stock_moved := old.stock_moved;
    -- Facture d'une vente, ou facture émise avant ce contrôle : son stock n'est pas suivi ici
    if coalesce(new.sale_id, old.sale_id) is not null
       or (not old.stock_moved and old.status <> 'brouillon') then
      return new;
    end if;
  else
    new.stock_moved := false;
    if new.sale_id is not null then return new; end if;
  end if;
  v_moves := new.status not in ('brouillon', 'annulee');
  perform app.move_invoice_stock(
    new.number,
    case when tg_op = 'UPDATE' and old.stock_moved then old.items else '[]'::jsonb end,
    case when tg_op = 'UPDATE' then old.boutique_id else new.boutique_id end,
    case when v_moves then new.items else '[]'::jsonb end,
    new.boutique_id,
    case when tg_op = 'UPDATE' and new.status = 'annulee' then 'Annulation de facture'
         when tg_op = 'UPDATE' and old.stock_moved then 'Modification de facture'
         else 'Vente sur facture' end,
    -- Première sortie : date de la facture ; corrections et annulations : date du jour
    case when not (tg_op = 'UPDATE' and (old.stock_moved or new.status = 'annulee')) then new.date end);
  new.stock_moved := v_moves;
  return new;
end;
$$;
-- « zz_ » : après la numérotation (déclencheurs BEFORE exécutés par ordre alphabétique)
drop trigger if exists zz_invoice_stock on public.invoices;
create trigger zz_invoice_stock before insert or update of items, status, boutique_id on public.invoices
  for each row execute function app.on_invoice_stock();

create or replace function app.on_invoice_deleted_stock() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then return old; end if;
  if old.stock_moved and old.sale_id is null then
    perform app.move_invoice_stock(old.number, old.items, old.boutique_id, '[]'::jsonb, old.boutique_id, 'Suppression de facture');
  end if;
  return old;
end;
$$;
drop trigger if exists invoice_deleted_stock on public.invoices;
create trigger invoice_deleted_stock after delete on public.invoices
  for each row execute function app.on_invoice_deleted_stock();

revoke all on function app.invoice_stock_lines(jsonb), app.move_invoice_stock(text, jsonb, text, jsonb, text, text, date), app.at_date(date),
  app.on_invoice_stock(), app.on_invoice_deleted_stock() from public, anon, authenticated;
