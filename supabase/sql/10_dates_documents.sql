-- =============================================================================
-- Le Peintre Pardier ERP — 10 · Date choisie reprise en caisse, en comptabilité et en stock
-- Mise à jour autonome (fonctions déjà incluses dans 02_functions.sql) : à exécuter
-- seule dans l'éditeur SQL de Supabase, après 09. Ré-exécutable sans risque.
--  1. les lignes créées automatiquement reprennent la date du document ;
--  2. les lignes déjà enregistrées sont corrigées ; leur ancienne date est
--     conservée dans app.dates_corrigees.
-- Annulations, remboursements et modifications gardent la date du jour.
-- =============================================================================
begin;

-- ---------------------------------------------------------------- 1. Fonctions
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

create or replace function app.on_expense_paid() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then return new; end if;
  if new.status = 'payee' and (tg_op = 'INSERT' or old.status <> 'payee') then
    -- Payée en espèces : la somme sort de la caisse du site de la dépense
    if new.payment_method = 'especes' then
      insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, expense_id)
      values ('', new.date, new.location_id, 'sortie', 'depense', new.amount, new.description, new.number, new.supplier, new.id);
    end if;
    perform app.add_journal(new.date,
      case when new.category = 'achats' then 'AC' when new.payment_method = 'especes' then 'CA' else 'BQ' end,
      new.description || ' — ' || new.supplier, new.number, jsonb_build_array(
        jsonb_build_object('account', app.expense_account(new.category), 'label', new.description, 'debit', new.amount, 'credit', 0),
        jsonb_build_object('account', app.treasury_account(new.payment_method), 'label', 'Paiement', 'debit', 0, 'credit', new.amount)
      ));
  end if;
  return new;
end;
$$;

create or replace function public.create_sale(p_sale jsonb, p_create_invoice boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_role text := app.my_role();
  v_me text := app.my_employee_id();
  v_sale public.sales;
  v_invoice public.invoices;
  v_item jsonb;
  v_total numeric;
begin
  if v_role is null then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  v_sale := jsonb_populate_record(null::public.sales, p_sale);
  v_sale.id := coalesce(v_sale.id, gen_random_uuid()::text);
  v_sale.number := coalesce(v_sale.number, '');
  if v_role not in ('super_admin', 'caissiere') and v_sale.seller_id <> v_me then
    raise exception 'Vous ne pouvez enregistrer que vos propres ventes' using errcode = '42501';
  end if;
  if v_role = 'caissiere' and v_sale.boutique_id <> app.my_location() then
    raise exception 'Vente hors de votre boutique' using errcode = '42501';
  end if;
  if v_sale.status = 'annulee' then
    raise exception 'Une vente ne peut pas être enregistrée directement comme annulée' using errcode = 'P0001';
  end if;
  if v_sale.payment_method = 'credit' and v_sale.client_id is null then
    raise exception 'Une vente à crédit doit être rattachée à un client' using errcode = 'P0001';
  end if;
  if jsonb_array_length(coalesce(v_sale.items, '[]'::jsonb)) = 0 then
    raise exception 'La vente ne contient aucune ligne' using errcode = 'P0001';
  end if;

  insert into public.sales select v_sale.* returning * into v_sale;

  if v_sale.status <> 'brouillon' then
    for v_item in select * from jsonb_array_elements(v_sale.items) loop
      if coalesce(v_item ->> 'productId', '') <> '' then
        insert into public.stock_movements (product_id, type, quantity, from_location_id, reason, reference, user_id, date)
        values (v_item ->> 'productId', 'sortie', (v_item ->> 'quantity')::integer, v_sale.boutique_id, 'Vente comptoir', v_sale.number, v_me, app.at_date(v_sale.date));
      end if;
    end loop;
  end if;

  if p_create_invoice and v_sale.client_id is not null and v_sale.status <> 'brouillon' then
    insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, sale_id)
    values ('', v_sale.client_id, v_sale.boutique_id, v_sale.date, v_sale.date, v_sale.items, 'emise', 0, v_sale.id)
    returning * into v_invoice;
    update public.sales set invoice_id = v_invoice.id where id = v_sale.id returning * into v_sale;
    if v_sale.payment_method <> 'credit' then
      select total into v_total from app.doc_totals(v_sale.items);
      insert into public.payments (invoice_id, date, amount, method, reference)
      values (v_invoice.id, v_sale.date, v_total, v_sale.payment_method, v_sale.number);
    end if;
  elsif v_sale.status <> 'brouillon' and v_sale.payment_method <> 'credit' then
    -- Vente payée sans facture (client comptoir) : écriture de vente et, en espèces, entrée en caisse
    select total into v_total from app.doc_totals(v_sale.items);
    perform app.add_journal(v_sale.date, case when v_sale.payment_method = 'especes' then 'CA' else 'BQ' end,
      'Vente ' || v_sale.number, v_sale.number, jsonb_build_array(
        jsonb_build_object('account', app.treasury_account(v_sale.payment_method), 'label', 'Vente comptoir', 'debit', v_total, 'credit', 0),
        jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', 0, 'credit', v_total)
      ));
    if v_sale.payment_method = 'especes' then
      insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, sale_id)
      values ('', v_sale.date, v_sale.boutique_id, 'entree', 'vente', v_total, 'Vente ' || v_sale.number, v_sale.number,
              coalesce((select c.name from public.clients c where c.id = v_sale.client_id), 'Client comptoir'), v_sale.id);
    end if;
  end if;

  perform app.log('Création', 'Ventes', 'Vente ' || v_sale.number);
  return to_jsonb(v_sale);
end;
$$;

create or replace function public.validate_inventory(p_id text)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_inv public.inventories;
  v_line record;
  v_current integer;
  v_n integer := 0;
begin
  select * into v_inv from public.inventories where id = p_id for update;
  if not found then raise exception 'Inventaire introuvable' using errcode = 'P0002'; end if;
  if not app.can_inventory(v_inv.location_id) then
    raise exception 'Accès refusé : vous ne pouvez pas valider cet inventaire' using errcode = '42501';
  end if;
  if v_inv.status <> 'en_cours' then
    raise exception 'Cet inventaire est déjà clôturé' using errcode = 'P0001';
  end if;
  if not exists (select 1 from public.inventory_lines where inventory_id = p_id and counted is not null) then
    raise exception 'Aucune quantité comptée : saisissez le comptage avant de valider' using errcode = 'P0001';
  end if;
  for v_line in select * from public.inventory_lines where inventory_id = p_id and counted is not null loop
    select coalesce((select sl.quantity from public.stock_levels sl where sl.product_id = v_line.product_id and sl.location_id = v_inv.location_id), 0)
      into v_current;
    if v_line.counted <> v_current then
      insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, user_id, date)
      values (v_line.product_id, 'ajustement', v_line.counted - v_current, v_inv.location_id,
              'Inventaire ' || v_inv.number || ' — ' || v_inv.label, v_inv.number, app.my_employee_id(), app.at_date(v_inv.date));
      v_n := v_n + 1;
    end if;
  end loop;
  update public.inventories
    set status = 'valide', validated_by = app.my_employee_id(), validated_at = now() at time zone 'Africa/Douala', adjustments = v_n
    where id = p_id;
  perform app.log('Validation', 'Inventaire', v_inv.number || ' — ' || v_n || ' ajustement(s)');
  return v_n;
end;
$$;

revoke all on function app.at_date(date), app.move_invoice_stock(text, jsonb, text, jsonb, text, text, date),
  app.on_invoice_stock(), app.on_expense_paid() from public, anon, authenticated;

-- ---------------------------------------------------------------- 2. Lignes déjà enregistrées
create table if not exists app.dates_corrigees (
  source text not null,
  ligne_id text not null,
  ancienne_date timestamp not null,
  nouvelle_date timestamp not null,
  corrige_le timestamp not null default (now() at time zone 'Africa/Douala'),
  primary key (source, ligne_id)
);
alter table app.dates_corrigees enable row level security;
revoke all on app.dates_corrigees from public, anon, authenticated;

-- Caisse : sorties des dépenses
insert into app.dates_corrigees (source, ligne_id, ancienne_date, nouvelle_date)
select 'caisse', m.id, m.date, e.date
from public.cash_movements m join public.expenses e on e.id = m.expense_id
where m.kind = 'depense' and m.date <> e.date
on conflict (source, ligne_id) do nothing;

-- Comptabilité : écritures des dépenses
insert into app.dates_corrigees (source, ligne_id, ancienne_date, nouvelle_date)
select 'comptabilite', j.id, j.date, e.date
from public.journal_entries j
join public.expenses e on e.number = j.reference and j.label = e.description || ' — ' || e.supplier
where e.status = 'payee' and j.journal in ('AC', 'CA', 'BQ') and j.date <> e.date
on conflict (source, ligne_id) do nothing;

-- Stock : ventes, factures hors vente, inventaires (l'heure de saisie est conservée)
insert into app.dates_corrigees (source, ligne_id, ancienne_date, nouvelle_date)
select 'stock', m.id, m.date, d.date + m.date::time
from public.stock_movements m
join (
  select number, date, 'Vente comptoir' as motif from public.sales
  union all
  select number, date, 'Vente sur facture' from public.invoices where sale_id is null
  union all
  select number, date, 'Inventaire ' || number || ' — ' || label from public.inventories
) d on d.number = m.reference and d.motif = m.reason
where m.date::date <> d.date
on conflict (source, ligne_id) do nothing;

update public.cash_movements m set date = c.nouvelle_date::date
from app.dates_corrigees c where c.source = 'caisse' and c.ligne_id = m.id and m.date = c.ancienne_date::date;
update public.journal_entries j set date = c.nouvelle_date::date
from app.dates_corrigees c where c.source = 'comptabilite' and c.ligne_id = j.id and j.date = c.ancienne_date::date;
update public.stock_movements m set date = c.nouvelle_date
from app.dates_corrigees c where c.source = 'stock' and c.ligne_id = m.id and m.date = c.ancienne_date;

commit;

-- Bilan : nombre de lignes corrigées
select source, count(*) as lignes_corrigees from app.dates_corrigees group by source order by source;
