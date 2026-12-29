-- =============================================================================
-- Le Peintre Pardier ERP — 02 · Fonctions, déclencheurs et opérations métier
-- À exécuter après 01_schema.sql.
--
-- Principes de sécurité :
--  * toutes les fonctions SECURITY DEFINER fixent search_path = '' et
--    qualifient chaque objet ;
--  * les opérations métier vérifient explicitement le rôle de l'appelant ;
--  * les automatismes (journal, stock, règlements) ne s'exécutent que pour
--    un utilisateur connecté (auth.uid() non nul) : les imports réalisés avec
--    la clé service_role (script de démonstration) ne sont pas dédoublés.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Identité de l'appelant
-- -----------------------------------------------------------------------------
create or replace function app.my_employee_id() returns text
language sql stable security definer set search_path = '' as $$
  select e.id from public.employees e
  where e.user_id = (select auth.uid()) and e.status in ('actif', 'conge')
  limit 1
$$;

create or replace function app.my_role() returns text
language sql stable security definer set search_path = '' as $$
  select e.role from public.employees e
  where e.user_id = (select auth.uid()) and e.status in ('actif', 'conge')
  limit 1
$$;

create or replace function app.my_location() returns text
language sql stable security definer set search_path = '' as $$
  select e.location_id from public.employees e
  where e.user_id = (select auth.uid()) and e.status in ('actif', 'conge')
  limit 1
$$;

create or replace function app.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(app.my_role() = 'super_admin', false)
$$;

-- -----------------------------------------------------------------------------
-- Numérotation
-- -----------------------------------------------------------------------------
create or replace function app.next_counter(p_key text) returns integer
language sql volatile security definer set search_path = '' as $$
  insert into app.counters as c (key, value) values (p_key, 1)
  on conflict (key) do update set value = c.value + 1
  returning value
$$;

-- Attribue un numéro si absent ou déjà utilisé (saisies concurrentes).
-- TG_ARGV[0] : type de numérotation, TG_ARGV[1] : colonne cible.
create or replace function app.assign_number() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_kind text := tg_argv[0];
  v_col text := tg_argv[1];
  v_current text := to_jsonb(new) ->> v_col;
  v_date date := coalesce((to_jsonb(new) ->> 'date')::date, current_date);
  v_year text := to_char(v_date, 'YYYY');
  v_key text;
  v_candidate text;
  v_n integer;
  v_dup boolean;
begin
  if v_current is not null and v_current <> '' then
    execute format('select exists (select 1 from %I.%I where %I = $1 and id <> $2)', tg_table_schema, tg_table_name, v_col)
      into v_dup using v_current, new.id;
    if not v_dup then
      return new;
    end if;
  end if;

  v_key := case v_kind
    when 'quote' then 'quote-' || to_char(v_date, 'YYYY-MM')
    when 'client' then 'client'
    when 'prospect' then 'prospect'
    when 'employee' then 'employee'
    else v_kind || '-' || v_year
  end;

  loop
    v_n := app.next_counter(v_key);
    v_candidate := case v_kind
      when 'sale' then 'VTE-' || v_year || '-' || lpad(v_n::text, 5, '0')
      when 'invoice' then 'FAC-' || v_year || '-' || lpad(v_n::text, 5, '0')
      when 'journal' then 'EC-' || v_year || '-' || lpad(v_n::text, 5, '0')
      when 'expense' then 'DEP-' || v_year || '-' || lpad(v_n::text, 4, '0')
      when 'quote' then lpad(v_n::text, 2, '0') || '/' || to_char(v_date, 'YYYY/MM')
      when 'client' then 'CLI-' || lpad(v_n::text, 4, '0')
      when 'prospect' then 'PRO-' || lpad(v_n::text, 4, '0')
      when 'employee' then 'LPP-' || lpad(v_n::text, 4, '0')
      when 'cash' then 'CAI-' || v_year || '-' || lpad(v_n::text, 5, '0')
      when 'inventory' then 'INV-' || v_year || '-' || lpad(v_n::text, 4, '0')
      when 'delivery' then 'BL-' || v_year || '-' || lpad(v_n::text, 5, '0')
    end;
    execute format('select exists (select 1 from %I.%I where %I = $1)', tg_table_schema, tg_table_name, v_col)
      into v_dup using v_candidate;
    exit when not v_dup;
  end loop;

  return jsonb_populate_record(new, jsonb_build_object(v_col, v_candidate));
end;
$$;

drop trigger if exists number_sales on public.sales;
create trigger number_sales before insert on public.sales for each row execute function app.assign_number('sale', 'number');
drop trigger if exists number_invoices on public.invoices;
create trigger number_invoices before insert on public.invoices for each row execute function app.assign_number('invoice', 'number');
drop trigger if exists number_journal on public.journal_entries;
create trigger number_journal before insert on public.journal_entries for each row execute function app.assign_number('journal', 'number');
drop trigger if exists number_expenses on public.expenses;
create trigger number_expenses before insert on public.expenses for each row execute function app.assign_number('expense', 'number');
drop trigger if exists number_quotes on public.quotes;
create trigger number_quotes before insert on public.quotes for each row execute function app.assign_number('quote', 'number');
drop trigger if exists number_clients on public.clients;
create trigger number_clients before insert on public.clients for each row execute function app.assign_number('client', 'code');
drop trigger if exists number_prospects on public.prospects;
create trigger number_prospects before insert on public.prospects for each row execute function app.assign_number('prospect', 'code');
drop trigger if exists number_employees on public.employees;
create trigger number_employees before insert on public.employees for each row execute function app.assign_number('employee', 'matricule');
drop trigger if exists number_inventories on public.inventories;
create trigger number_inventories before insert on public.inventories for each row execute function app.assign_number('inventory', 'number');
drop trigger if exists number_cash on public.cash_movements;
create trigger number_cash before insert on public.cash_movements for each row execute function app.assign_number('cash', 'number');

-- -----------------------------------------------------------------------------
-- Calculs de documents (identiques à lib/calc.ts)
-- -----------------------------------------------------------------------------
-- Total d'un document : somme des lignes après remises (pas de TVA)
drop function if exists app.doc_totals(jsonb);
create or replace function app.doc_totals(p_items jsonb, out total numeric)
language sql immutable set search_path = '' as $$
  select round(coalesce(sum((i ->> 'quantity')::numeric * (i ->> 'unitPrice')::numeric
                            * (1 - coalesce((i ->> 'discount')::numeric, 0) / 100)), 0))
  from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
$$;

create or replace function app.treasury_account(p_method text) returns text
language sql immutable set search_path = '' as $$
  select case p_method when 'especes' then '571' when 'mobile_money' then '585' else '521' end
$$;

create or replace function app.expense_account(p_category text) returns text
language sql immutable set search_path = '' as $$
  select case p_category
    when 'loyer' then '622' when 'transport' then '612' when 'parking' then '612' when 'chantier' then '605' when 'fournitures' then '605'
    when 'marketing' then '627' when 'maintenance' then '624' when 'energie' then '6051'
    when 'telecom' then '628' when 'impots' then '641' when 'achats' then '601' else '658' end
$$;

create or replace function app.add_journal(p_date date, p_journal text, p_label text, p_reference text, p_lines jsonb)
returns void language sql volatile security definer set search_path = '' as $$
  -- Les lignes à zéro ne sont pas reportées
  insert into public.journal_entries (number, date, journal, label, reference, lines, status)
  values ('', p_date, p_journal, p_label, p_reference,
          coalesce((select jsonb_agg(l) from jsonb_array_elements(p_lines) l
                    where coalesce((l ->> 'debit')::numeric, 0) <> 0 or coalesce((l ->> 'credit')::numeric, 0) <> 0), '[]'::jsonb),
          'valide')
$$;

create or replace function app.log(p_action text, p_module text, p_details text)
returns void language sql volatile security definer set search_path = '' as $$
  insert into public.activity_logs (user_id, action, module, details)
  select app.my_employee_id(), p_action, p_module, p_details
  where app.my_employee_id() is not null
$$;

-- -----------------------------------------------------------------------------
-- Automatismes
-- -----------------------------------------------------------------------------

-- Facture émise → écriture de vente (411 / 701)
create or replace function app.on_invoice_journal() returns trigger
language plpgsql security definer set search_path = '' as $$
declare t record;
begin
  if (select auth.uid()) is null then return new; end if;
  if new.status in ('brouillon', 'annulee') then return new; end if;
  if tg_op = 'UPDATE' and old.status <> 'brouillon' then return new; end if;
  select * into t from app.doc_totals(new.items);
  perform app.add_journal(new.date, 'VE', 'Facture ' || new.number, new.number, jsonb_build_array(
    jsonb_build_object('account', '411', 'label', 'Client — ' || new.number, 'debit', t.total, 'credit', 0),
    jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', 0, 'credit', t.total)
  ));
  return new;
end;
$$;
drop trigger if exists invoice_journal on public.invoices;
create trigger invoice_journal after insert or update of status on public.invoices
  for each row execute function app.on_invoice_journal();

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
  -- Facture livrée en plusieurs fois : ce sont ses bons de livraison qui sortent le stock
  if new.delivery_mode = 'livraisons' then
    new.stock_moved := false;
    return new;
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

-- Une vente n'a qu'une facture, et la facture d'une vente reprend ses articles :
-- c'est la vente qui sort le stock, jamais sa facture (pas de double sortie).
create or replace function app.guard_invoice_sale() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_sale public.sales;
  v_other text;
begin
  if tg_op = 'UPDATE' then
    if new.sale_id is distinct from old.sale_id then
      raise exception 'Le lien entre une facture et sa vente ne peut pas être modifié' using errcode = 'P0001';
    end if;
    return new;
  end if;
  if new.sale_id is null then return new; end if;
  select * into v_sale from public.sales where id = new.sale_id;
  if not found then
    raise exception 'Vente introuvable' using errcode = 'P0002';
  end if;
  if v_sale.status in ('brouillon', 'annulee') then
    raise exception 'La vente % n''est pas validée : elle ne peut pas être facturée', v_sale.number using errcode = 'P0001';
  end if;
  select number into v_other from public.invoices where sale_id = new.sale_id and status <> 'annulee' limit 1;
  if v_other is not null then
    raise exception 'La vente % est déjà facturée (facture %)', v_sale.number, v_other using errcode = 'P0001';
  end if;
  -- Mêmes articles et même boutique que la vente
  new.items := v_sale.items;
  new.boutique_id := v_sale.boutique_id;
  new.client_id := coalesce(new.client_id, v_sale.client_id);
  return new;
end;
$$;
drop trigger if exists invoice_sale_guard on public.invoices;
create trigger invoice_sale_guard before insert or update of sale_id on public.invoices
  for each row execute function app.guard_invoice_sale();

-- La vente pointe vers sa facture
create or replace function app.link_invoice_sale() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.sale_id is not null then
    update public.sales set invoice_id = new.id where id = new.sale_id and invoice_id is distinct from new.id;
  end if;
  return new;
end;
$$;
drop trigger if exists invoice_sale_link on public.invoices;
create trigger invoice_sale_link after insert on public.invoices
  for each row execute function app.link_invoice_sale();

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

-- Règlement → mise à jour de la facture + écriture de trésorerie
create or replace function app.on_payment() returns trigger
language plpgsql security definer set search_path = '' as $$
declare inv public.invoices; v_total numeric; v_paid numeric;
begin
  if (select auth.uid()) is null then return new; end if;
  select * into inv from public.invoices where id = new.invoice_id for update;
  if inv.status in ('brouillon', 'annulee') then
    raise exception '%', case inv.status
      when 'brouillon' then 'Impossible d''encaisser une facture en brouillon : émettez-la d''abord'
      else 'Impossible d''encaisser une facture annulée' end using errcode = 'P0001';
  end if;
  select total into v_total from app.doc_totals(inv.items);
  v_paid := inv.amount_paid + new.amount;
  if v_paid > v_total + 1 then
    raise exception 'Le montant encaissé dépasse le reste à payer de la facture' using errcode = 'P0001';
  end if;
  update public.invoices
    set amount_paid = v_paid, status = case when v_paid >= v_total then 'payee' else 'partielle' end
    where id = inv.id;
  -- Avance de proforma reprise : l'argent est déjà en caisse et au 4191, qui solde le client
  if new.from_advance then
    if current_setting('app.converting_quote', true) is distinct from 'on' then
      raise exception 'Seule la facturation d''une proforma reprend ses avances' using errcode = 'P0001';
    end if;
    perform app.add_journal(new.date, 'OD', 'Règlement ' || inv.number, new.reference, jsonb_build_array(
      jsonb_build_object('account', '4191', 'label', 'Avance client reprise', 'debit', new.amount, 'credit', 0),
      jsonb_build_object('account', '411', 'label', 'Client — ' || inv.number, 'debit', 0, 'credit', new.amount)
    ));
    return new;
  end if;
  perform app.add_journal(new.date, case when new.method = 'especes' then 'CA' else 'BQ' end,
    'Règlement ' || inv.number, new.reference, jsonb_build_array(
      jsonb_build_object('account', app.treasury_account(new.method), 'label', 'Encaissement client', 'debit', new.amount, 'credit', 0),
      jsonb_build_object('account', '411', 'label', 'Client — ' || inv.number, 'debit', 0, 'credit', new.amount)
    ));
  -- Espèces : l'argent entre dans la caisse de la boutique de la facture
  if new.method = 'especes' then
    insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, payment_id)
    values ('', new.date, inv.boutique_id, 'entree', 'encaissement', new.amount, 'Règlement facture ' || inv.number, inv.number,
            (select c.name from public.clients c where c.id = inv.client_id), new.id);
  end if;
  return new;
end;
$$;
drop trigger if exists payment_apply on public.payments;
create trigger payment_apply after insert on public.payments for each row execute function app.on_payment();

-- Mouvement de stock → niveaux de stock
create or replace function app.adjust_stock(p_product text, p_location text, p_delta integer)
returns void language sql volatile security definer set search_path = '' as $$
  insert into public.stock_levels as s (product_id, location_id, quantity)
  values (p_product, p_location, greatest(0, p_delta))
  on conflict (product_id, location_id) do update set quantity = greatest(0, s.quantity + p_delta)
$$;

create or replace function app.on_stock_movement() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then return new; end if;
  if new.type = 'entree' and new.to_location_id is not null then
    perform app.adjust_stock(new.product_id, new.to_location_id, new.quantity);
  elsif new.type = 'sortie' and new.from_location_id is not null then
    perform app.adjust_stock(new.product_id, new.from_location_id, -new.quantity);
  elsif new.type = 'transfert' then
    if new.from_location_id is null or new.to_location_id is null or new.from_location_id = new.to_location_id then
      raise exception 'Transfert invalide : origine et destination requises et distinctes' using errcode = 'P0001';
    end if;
    perform app.adjust_stock(new.product_id, new.from_location_id, -new.quantity);
    perform app.adjust_stock(new.product_id, new.to_location_id, new.quantity);
  elsif new.type = 'ajustement' and new.to_location_id is not null then
    perform app.adjust_stock(new.product_id, new.to_location_id, new.quantity);
  end if;
  return new;
end;
$$;
drop trigger if exists stock_movement_apply on public.stock_movements;
create trigger stock_movement_apply after insert on public.stock_movements for each row execute function app.on_stock_movement();

-- Suppression d'une boutique ou d'un entrepôt : ses niveaux de stock disparaissent avec lui
create or replace function app.on_location_deleted() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.stock_levels where location_id = old.id;
  return old;
end;
$$;
drop trigger if exists shop_deleted on public.shops;
create trigger shop_deleted after delete on public.shops for each row execute function app.on_location_deleted();
drop trigger if exists warehouse_deleted on public.warehouses;
create trigger warehouse_deleted after delete on public.warehouses for each row execute function app.on_location_deleted();

-- Contrôle du stock disponible avant une sortie ou un transfert
create or replace function app.check_stock() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_available integer;
begin
  if (select auth.uid()) is null then return new; end if;
  new.user_id := coalesce(app.my_employee_id(), new.user_id);
  if new.type in ('sortie', 'transfert') then
    select quantity into v_available from public.stock_levels where product_id = new.product_id and location_id = new.from_location_id;
    if coalesce(v_available, 0) < new.quantity then
      raise exception 'Stock insuffisant pour « % » : % disponible(s), % demandé(s)',
        (select p.name from public.products p where p.id = new.product_id),
        coalesce(v_available, 0), new.quantity using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists stock_movement_check on public.stock_movements;
create trigger stock_movement_check before insert on public.stock_movements for each row execute function app.check_stock();

-- Dépense payée → écriture d'achat / de trésorerie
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
drop trigger if exists expense_paid on public.expenses;
create trigger expense_paid after insert or update of status on public.expenses for each row execute function app.on_expense_paid();

-- -----------------------------------------------------------------------------
-- Garde-fous (champs réservés à l'administration)
-- -----------------------------------------------------------------------------
create or replace function app.guard_owner() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or app.is_admin() then return new; end if;
  if (to_jsonb(new) ->> tg_argv[0]) is distinct from (to_jsonb(old) ->> tg_argv[0]) then
    raise exception 'Seul un administrateur peut réattribuer cet élément' using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_clients on public.clients;
create trigger guard_clients before update on public.clients for each row execute function app.guard_owner('owner_id');
drop trigger if exists guard_prospects on public.prospects;
create trigger guard_prospects before update on public.prospects for each row execute function app.guard_owner('owner_id');
drop trigger if exists guard_quotes on public.quotes;
create trigger guard_quotes before update on public.quotes for each row execute function app.guard_owner('owner_id');
drop trigger if exists guard_opportunities on public.opportunities;
create trigger guard_opportunities before update on public.opportunities for each row execute function app.guard_owner('owner_id');
drop trigger if exists guard_followups on public.followups;
create trigger guard_followups before update on public.followups for each row execute function app.guard_owner('owner_id');
drop trigger if exists guard_appointments on public.appointments;
create trigger guard_appointments before update on public.appointments for each row execute function app.guard_owner('assigned_to');

-- Dépenses : seul l'administrateur décide du statut
create or replace function app.guard_expense() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or app.is_admin() then return new; end if;
  -- Modification encadrée par public.update_expense (caissière de la boutique)
  if current_setting('app.expense_edit', true) = 'on' then return new; end if;
  if new.status is distinct from old.status or new.approved_by is distinct from old.approved_by then
    raise exception 'Seul un administrateur peut approuver, rejeter ou payer une dépense' using errcode = '42501';
  end if;
  if old.status <> 'en_attente' then
    raise exception 'Une dépense traitée ne peut plus être modifiée' using errcode = '42501';
  end if;
  if new.submitted_by is distinct from old.submitted_by then
    raise exception 'Le demandeur ne peut pas être modifié' using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_expenses on public.expenses;
create trigger guard_expenses before update on public.expenses for each row execute function app.guard_expense();

-- Congés : l'employé ne peut qu'annuler ou modifier une demande en attente
create or replace function app.guard_leave() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or app.is_admin() then return new; end if;
  if new.status is distinct from old.status then
    if new.status <> 'annule' then
      raise exception 'Seul un administrateur peut approuver ou refuser un congé' using errcode = '42501';
    end if;
    return new;
  end if;
  if old.status <> 'en_attente' then
    raise exception 'Une demande traitée ne peut plus être modifiée' using errcode = '42501';
  end if;
  if new.employee_id is distinct from old.employee_id or new.approver_id is distinct from old.approver_id then
    raise exception 'Modification non autorisée' using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_leaves on public.leaves;
create trigger guard_leaves before update on public.leaves for each row execute function app.guard_leave();

-- Pointage : un employé ne pointe que pour lui-même et pour aujourd'hui
-- Heures supplémentaires d'une journée : temps effectif au-delà de 8 h (en minutes)
create or replace function app.overtime_minutes(p_in text, p_out text, p_break integer)
returns integer language sql immutable set search_path = '' as $$
  select case
    when p_in is null or p_out is null or p_out <= p_in then 0
    else greatest(0,
      (split_part(p_out, ':', 1)::int * 60 + split_part(p_out, ':', 2)::int)
      - (split_part(p_in, ':', 1)::int * 60 + split_part(p_in, ':', 2)::int)
      - coalesce(p_break, 0) - 480)
  end
$$;

create or replace function app.guard_attendance() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or app.is_admin() then return new; end if;
  if new.employee_id <> app.my_employee_id() or new.date <> (now() at time zone 'Africa/Douala')::date then
    raise exception 'Vous ne pouvez pointer que pour vous-même, le jour même' using errcode = '42501';
  end if;
  -- Un employé ne fixe pas ses heures supplémentaires : elles découlent de ses heures d'arrivée et de départ
  new.overtime_minutes := least(720, app.overtime_minutes(new.check_in, new.check_out, new.break_minutes));
  return new;
end;
$$;
drop trigger if exists guard_attendance on public.attendance;
create trigger guard_attendance before insert or update on public.attendance for each row execute function app.guard_attendance();

-- -----------------------------------------------------------------------------
-- Annuaire des employés (colonnes non sensibles, visibles par tous les connectés)
-- -----------------------------------------------------------------------------
create or replace function public.employee_directory()
returns table (
  id text, matricule text, first_name text, last_name text, gender text, email text, phone text,
  department text, "position" text, location_id text, role text, status text, photo jsonb
)
language sql stable security definer set search_path = '' as $$
  select e.id, e.matricule, e.first_name, e.last_name, e.gender, e.email, e.phone,
         e.department, e.position, e.location_id, e.role, e.status, e.documents -> 'photo'
  from public.employees e
  where app.my_employee_id() is not null
$$;

-- -----------------------------------------------------------------------------
-- Opérations métier (appelées par l'application via supabase.rpc)
-- -----------------------------------------------------------------------------

-- Vente : enregistre la vente, sort le stock, crée la facture et l'encaissement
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

-- Annulation : réintègre le stock et annule la facture liée
create or replace function public.cancel_sale(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_role text := app.my_role();
  v_sale public.sales;
  v_item jsonb;
  v_total numeric;
  v_refund numeric;
begin
  select * into v_sale from public.sales where id = p_id for update;
  if not found then raise exception 'Vente introuvable' using errcode = 'P0002'; end if;
  if not (v_role = 'super_admin'
          or (v_role = 'caissiere' and v_sale.boutique_id = app.my_location())
          or (v_role is not null and v_sale.seller_id = app.my_employee_id())) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if v_sale.status = 'annulee' then return; end if;
  if v_sale.status <> 'brouillon' then
    for v_item in select * from jsonb_array_elements(v_sale.items) loop
      if coalesce(v_item ->> 'productId', '') <> '' then
        insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, user_id)
        values (v_item ->> 'productId', 'entree', (v_item ->> 'quantity')::integer, v_sale.boutique_id, 'Annulation de vente', v_sale.number, app.my_employee_id());
      end if;
    end loop;
  end if;
  if v_sale.status <> 'brouillon' and v_sale.payment_method <> 'credit' then
    select total into v_total from app.doc_totals(v_sale.items);
    if v_sale.invoice_id is null then
      -- Contre-passation de l'écriture de vente comptoir
      perform app.add_journal((now() at time zone 'Africa/Douala')::date, case when v_sale.payment_method = 'especes' then 'CA' else 'BQ' end,
        'Annulation vente ' || v_sale.number, v_sale.number, jsonb_build_array(
          jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', v_total, 'credit', 0),
          jsonb_build_object('account', app.treasury_account(v_sale.payment_method), 'label', 'Remboursement client', 'debit', 0, 'credit', v_total)
        ));
    end if;
    -- Espèces rendues au client : sortie de caisse
    if v_sale.payment_method = 'especes' then
      v_refund := case when v_sale.invoice_id is null then v_total
                       else coalesce((select sum(p.amount) from public.payments p where p.invoice_id = v_sale.invoice_id and p.method = 'especes'), 0) end;
      if v_refund > 0 then
        insert into public.cash_movements (number, location_id, direction, kind, amount, label, reference, sale_id)
        values ('', v_sale.boutique_id, 'sortie', 'annulation', v_refund, 'Remboursement — annulation vente ' || v_sale.number, v_sale.number, v_sale.id);
      end if;
    end if;
  end if;
  update public.sales set status = 'annulee' where id = p_id;
  if v_sale.invoice_id is not null then
    update public.invoices set status = 'annulee' where id = v_sale.invoice_id;
  end if;
  perform app.log('Annulation', 'Ventes', 'Vente ' || v_sale.number);
end;
$$;

-- Modification d'une vente (caissière de la boutique, administration).
-- La vente garde son numéro ; seuls les écarts sont répercutés : mouvements de stock,
-- facture liée et son encaissement, écritures et caisse.
create or replace function public.update_sale(p_id text, p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_role text := app.my_role();
  v_old public.sales;
  v_new public.sales;
  v_inv public.invoices;
  v_auto public.payments;
  v_old_total numeric;
  v_new_total numeric;
  v_other numeric;
  v_pay numeric;
  v_old_cash numeric := 0;
  v_new_cash numeric := 0;
  v_money_changed boolean;
  r record;
begin
  select * into v_old from public.sales where id = p_id for update;
  if not found then raise exception 'Vente introuvable' using errcode = 'P0002'; end if;
  v_new := v_old;
  v_new.date := coalesce((p ->> 'date')::date, v_old.date);
  v_new.boutique_id := coalesce(p ->> 'boutiqueId', v_old.boutique_id);
  v_new.seller_id := coalesce(p ->> 'sellerId', v_old.seller_id);
  v_new.client_id := case when p ? 'clientId' then nullif(p ->> 'clientId', '') else v_old.client_id end;
  v_new.channel := coalesce(p ->> 'channel', v_old.channel);
  v_new.payment_method := coalesce(p ->> 'paymentMethod', v_old.payment_method);
  v_new.status := coalesce(p ->> 'status', v_old.status);
  v_new.items := coalesce(p -> 'items', v_old.items);
  v_new.notes := case when p ? 'notes' then nullif(p ->> 'notes', '') else v_old.notes end;

  if not (v_role = 'super_admin'
          or (v_role = 'caissiere' and v_old.boutique_id = app.my_location() and v_new.boutique_id = app.my_location())) then
    raise exception 'Accès refusé : seules la caissière de la boutique et l''administration modifient une vente' using errcode = '42501';
  end if;
  if v_old.status = 'annulee' then
    raise exception 'Une vente annulée ne peut plus être modifiée' using errcode = 'P0001';
  end if;
  if v_new.status = 'annulee' then
    raise exception 'Utilisez « Annuler la vente » pour annuler une vente' using errcode = 'P0001';
  end if;
  if v_new.payment_method = 'credit' and v_new.client_id is null then
    raise exception 'Une vente à crédit doit être rattachée à un client' using errcode = 'P0001';
  end if;
  if jsonb_array_length(coalesce(v_new.items, '[]'::jsonb)) = 0 then
    raise exception 'La vente ne contient aucune ligne' using errcode = 'P0001';
  end if;
  if v_old.invoice_id is not null then
    select * into v_inv from public.invoices where id = v_old.invoice_id for update;
  end if;
  if v_inv.id is not null then
    if v_inv.status = 'annulee' then
      raise exception 'La facture % de cette vente est annulée', v_inv.number using errcode = 'P0001';
    end if;
    if v_new.client_id is null then
      raise exception 'Une vente facturée doit rester rattachée à un client' using errcode = 'P0001';
    end if;
    if v_new.status = 'brouillon' then
      raise exception 'Une vente facturée ne peut pas repasser en brouillon' using errcode = 'P0001';
    end if;
  end if;

  -- Stock : un mouvement par écart (produit, boutique) entre l'ancienne et la nouvelle vente
  for r in
    select x.pid, x.loc, sum(x.q)::integer d from (
      select i ->> 'productId' pid, v_old.boutique_id loc, -(i ->> 'quantity')::integer q
      from jsonb_array_elements(v_old.items) i where v_old.status <> 'brouillon'
      union all
      select i ->> 'productId', v_new.boutique_id, (i ->> 'quantity')::integer
      from jsonb_array_elements(v_new.items) i where v_new.status <> 'brouillon'
    ) x
    where coalesce(x.pid, '') <> ''
    group by x.pid, x.loc having sum(x.q) <> 0
    order by sum(x.q) -- retours en stock d'abord
  loop
    if r.d > 0 then
      insert into public.stock_movements (product_id, type, quantity, from_location_id, reason, reference, user_id)
      values (r.pid, 'sortie', r.d, r.loc, 'Modification de vente', v_old.number, app.my_employee_id());
    else
      insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, user_id)
      values (r.pid, 'entree', -r.d, r.loc, 'Modification de vente', v_old.number, app.my_employee_id());
    end if;
  end loop;

  update public.sales set
    date = v_new.date, boutique_id = v_new.boutique_id, seller_id = v_new.seller_id, client_id = v_new.client_id,
    channel = v_new.channel, payment_method = v_new.payment_method, status = v_new.status, items = v_new.items, notes = v_new.notes
  where id = p_id
  returning * into v_new;

  select total into v_old_total from app.doc_totals(v_old.items);
  select total into v_new_total from app.doc_totals(v_new.items);

  if v_inv.id is not null then
    -- Vente facturée : la facture suit la vente ; l'encaissement automatique (référence = n° de vente) est recalculé
    select * into v_auto from public.payments where invoice_id = v_inv.id and reference = v_old.number order by date limit 1;
    select coalesce(sum(amount), 0) into v_other from public.payments where invoice_id = v_inv.id and id is distinct from v_auto.id;
    if v_other > v_new_total then
      raise exception 'Le nouveau total (% FCFA) est inférieur aux règlements déjà reçus sur la facture % (% FCFA)',
        app.fmt_amount(v_new_total), v_inv.number, app.fmt_amount(v_other) using errcode = 'P0001';
    end if;
    v_money_changed := v_new_total <> v_old_total or v_new.payment_method <> v_old.payment_method
                       or v_new.boutique_id <> v_old.boutique_id or v_new.date <> v_old.date;
    update public.invoices set
      client_id = v_new.client_id, boutique_id = v_new.boutique_id, date = v_new.date,
      due_date = case when due_date = v_inv.date then v_new.date else greatest(due_date, v_new.date) end,
      items = v_new.items
    where id = v_inv.id;
    if v_money_changed then
      delete from public.journal_entries where journal = 'VE' and reference = v_inv.number;
      perform app.add_journal(v_new.date, 'VE', 'Facture ' || v_inv.number, v_inv.number, jsonb_build_array(
        jsonb_build_object('account', '411', 'label', 'Client — ' || v_inv.number, 'debit', v_new_total, 'credit', 0),
        jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', 0, 'credit', v_new_total)));
      if v_auto.id is not null then
        -- Les espèces de l'ancien encaissement sortent de la caisse ; le nouvel encaissement les réinscrit
        if v_auto.method = 'especes' then
          insert into public.cash_movements (number, location_id, direction, kind, amount, label, reference, sale_id)
          values ('', v_old.boutique_id, 'sortie', 'annulation', v_auto.amount, 'Modification vente ' || v_old.number || ' — reprise de l''encaissement', v_old.number, v_old.id);
        end if;
        delete from public.journal_entries where label = 'Règlement ' || v_inv.number and reference = v_old.number;
        delete from public.payments where id = v_auto.id;
      end if;
      v_pay := case when v_new.payment_method = 'credit' then 0 else v_new_total - v_other end;
      update public.invoices set amount_paid = v_other,
        status = case when v_other > 0 and v_other >= v_new_total then 'payee' when v_other > 0 then 'partielle' else 'emise' end
      where id = v_inv.id;
      if v_pay > 0 then
        insert into public.payments (invoice_id, date, amount, method, reference)
        values (v_inv.id, v_new.date, v_pay, v_new.payment_method, v_new.number);
      end if;
    end if;
  else
    -- Vente comptoir : écriture de vente remplacée, seul l'écart d'espèces passe en caisse
    delete from public.journal_entries where reference = v_old.number and label = 'Vente ' || v_old.number;
    if v_old.status <> 'brouillon' and v_old.payment_method = 'especes' then v_old_cash := v_old_total; end if;
    if v_new.status <> 'brouillon' and v_new.payment_method <> 'credit' then
      perform app.add_journal(v_new.date, case when v_new.payment_method = 'especes' then 'CA' else 'BQ' end,
        'Vente ' || v_new.number, v_new.number, jsonb_build_array(
          jsonb_build_object('account', app.treasury_account(v_new.payment_method), 'label', 'Vente comptoir', 'debit', v_new_total, 'credit', 0),
          jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', 0, 'credit', v_new_total)));
      if v_new.payment_method = 'especes' then v_new_cash := v_new_total; end if;
    end if;
    for r in
      select x.loc, sum(x.amt) d from (values (v_old.boutique_id, -v_old_cash), (v_new.boutique_id, v_new_cash)) x(loc, amt)
      group by x.loc having sum(x.amt) <> 0
    loop
      if r.d > 0 then
        insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, sale_id)
        values ('', v_new.date, r.loc, 'entree', 'vente', r.d, 'Modification vente ' || v_new.number || ' — complément', v_new.number,
                coalesce((select c.name from public.clients c where c.id = v_new.client_id), 'Client comptoir'), v_new.id);
      else
        insert into public.cash_movements (number, location_id, direction, kind, amount, label, reference, sale_id)
        values ('', r.loc, 'sortie', 'annulation', -r.d, 'Modification vente ' || v_new.number || ' — remboursement', v_new.number, v_new.id);
      end if;
    end loop;
  end if;

  perform app.log('Modification', 'Ventes', 'Vente ' || v_new.number);
  return to_jsonb(v_new);
end;
$$;

-- Proforma → facture. La facture reprend toutes les lignes (remises comprises), dans la
-- boutique choisie. Livraison immédiate : ses produits sortent du stock à l'émission ;
-- livraisons : ses bons de livraison les sortiront au fil du chantier.
-- Les avances de la proforma, déjà en caisse et au 4191, deviennent des règlements de la facture.
drop function if exists public.convert_quote_to_invoice(text);
drop function if exists public.convert_quote_to_invoice(text, text);
create or replace function public.convert_quote_to_invoice(p_quote_id text, p_boutique text default null, p_delivery_mode text default 'immediate')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_quote public.quotes;
  v_client public.clients;
  v_invoice public.invoices;
  v_shop text;
  v_adv jsonb;
begin
  select * into v_quote from public.quotes where id = p_quote_id for update;
  if not found then raise exception 'Proforma introuvable' using errcode = 'P0002'; end if;
  if not (app.is_admin() or (app.my_employee_id() is not null and v_quote.owner_id = app.my_employee_id())) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if v_quote.invoice_id is not null then
    raise exception 'Cette proforma a déjà été facturée' using errcode = 'P0001';
  end if;
  if coalesce(p_delivery_mode, 'immediate') not in ('immediate', 'livraisons') then
    raise exception 'Mode de livraison invalide' using errcode = 'P0001';
  end if;
  select * into v_client from public.clients where id = v_quote.client_id;
  -- Boutique choisie, sinon celle de l'utilisateur, sinon la première
  select s.id into v_shop from public.shops s where s.id = p_boutique;
  if p_boutique is not null and v_shop is null then
    raise exception 'Boutique introuvable' using errcode = 'P0002';
  end if;
  if v_shop is null then select s.id into v_shop from public.shops s where s.id = app.my_location(); end if;
  if v_shop is null then select s.id into v_shop from public.shops s order by s.code limit 1; end if;
  insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, quote_id, delivery_mode)
  values ('', v_quote.client_id, v_shop, current_date,
          current_date + case when v_client.type = 'entreprise' then 30 else 7 end,
          v_quote.items, 'emise', 0, v_quote.id, coalesce(p_delivery_mode, 'immediate'))
  returning * into v_invoice;
  -- Avances déjà reçues (caisse et 4191 à leur date) → règlements de la facture
  perform set_config('app.converting_quote', 'on', true);
  for v_adv in select * from jsonb_array_elements(coalesce(v_quote.advances, '[]'::jsonb)) loop
    if coalesce((v_adv ->> 'amount')::numeric, 0) > 0 then
      insert into public.payments (invoice_id, date, amount, method, reference, from_advance)
      values (v_invoice.id, coalesce((v_adv ->> 'date')::date, current_date), (v_adv ->> 'amount')::numeric,
              app.advance_method(v_adv ->> 'method'),
              'Avance proforma ' || v_quote.number || coalesce(' — ' || nullif(trim(v_adv ->> 'label'), ''), ''), true);
    end if;
  end loop;
  perform set_config('app.converting_quote', 'off', true);
  select * into v_invoice from public.invoices where id = v_invoice.id;
  update public.quotes set status = 'accepte', invoice_id = v_invoice.id where id = v_quote.id;
  perform app.log('Facturation', 'Devis', 'Proforma ' || v_quote.number || ' → ' || v_invoice.number);
  return to_jsonb(v_invoice);
end;
$$;

-- Prospect → client
create or replace function public.convert_prospect(p_id text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_p public.prospects;
  v_client public.clients;
begin
  select * into v_p from public.prospects where id = p_id for update;
  if not found then raise exception 'Prospect introuvable' using errcode = 'P0002'; end if;
  if not (app.is_admin() or v_p.owner_id = app.my_employee_id()) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if v_p.status = 'converti' then return null; end if;
  insert into public.clients (code, type, name, contact_name, email, phone, city, address, segment, status, owner_id, credit_limit, notes)
  values ('', v_p.type, v_p.name, v_p.contact_name, v_p.email, v_p.phone, v_p.city, v_p.city, v_p.segment, 'actif', v_p.owner_id, 0,
          'Converti depuis le prospect ' || v_p.code || ' — besoin : ' || v_p.need)
  returning * into v_client;
  update public.prospects set status = 'converti', client_id = v_client.id, last_contact = current_date, next_action = null where id = p_id;
  update public.followups set target_type = 'client', target_id = v_client.id
    where target_type = 'prospect' and target_id = p_id and status = 'a_faire';
  perform app.log('Conversion', 'Prospects', v_p.name || ' → client ' || v_client.code);
  return v_client.code;
end;
$$;

-- Compte rendu de relance (+ relance suivante éventuelle)
create or replace function public.complete_followup(p_id text, p_outcome text, p_next_date date default null, p_next_channel text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare v_f public.followups;
begin
  select * into v_f from public.followups where id = p_id for update;
  if not found then raise exception 'Relance introuvable' using errcode = 'P0002'; end if;
  if not (app.is_admin() or v_f.owner_id = app.my_employee_id()) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if length(trim(coalesce(p_outcome, ''))) < 3 then
    raise exception 'Compte rendu requis' using errcode = 'P0001';
  end if;
  update public.followups set status = 'fait', outcome = p_outcome, done_at = current_date where id = p_id;
  if v_f.target_type = 'prospect' then
    update public.prospects set last_contact = current_date,
      status = case when status = 'nouveau' then 'contacte' else status end
      where id = v_f.target_id;
  end if;
  if p_next_date is not null then
    insert into public.followups (target_type, target_id, subject, channel, priority, due_date, status, owner_id, notes)
    values (v_f.target_type, v_f.target_id, v_f.subject, coalesce(p_next_channel, v_f.channel), v_f.priority, p_next_date, 'a_faire', v_f.owner_id, 'Suite : ' || p_outcome);
  end if;
  perform app.log('Relance', 'Relances', v_f.subject || ' — ' || p_outcome);
end;
$$;

-- Génère les relances manquantes du périmètre de l'appelant
create or replace function public.generate_followups()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_role text := app.my_role();
  v_me text := app.my_employee_id();
  v_loc text := app.my_location();
  v_count integer := 0;
  v_n integer;
begin
  if v_role is null then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;

  insert into public.followups (target_type, target_id, subject, channel, priority, due_date, status, owner_id)
  select 'facture', i.id, 'Relance paiement ' || i.number, 'appel',
         case when i.due_date < current_date - 30 then 'haute' else 'normale' end,
         current_date, 'a_faire', coalesce(c.owner_id, v_me)
  from public.invoices i
  join public.clients c on c.id = i.client_id
  where i.status in ('emise', 'partielle') and i.due_date < current_date
    and (v_role = 'super_admin' or (v_role = 'caissiere' and i.boutique_id = v_loc) or (v_role <> 'caissiere' and c.owner_id = v_me))
    and not exists (select 1 from public.followups f where f.target_type = 'facture' and f.target_id = i.id and f.status in ('a_faire', 'reporte'));
  get diagnostics v_n = row_count;
  v_count := v_count + v_n;

  insert into public.followups (target_type, target_id, subject, channel, priority, due_date, status, owner_id)
  select 'devis', q.id, 'Relance devis ' || q.number, 'appel', 'normale', current_date, 'a_faire', q.owner_id
  from public.quotes q
  where q.status = 'envoye' and q.date <= current_date - 7
    and (v_role = 'super_admin' or q.owner_id = v_me)
    and not exists (select 1 from public.followups f where f.target_type = 'devis' and f.target_id = q.id and f.status in ('a_faire', 'reporte'));
  get diagnostics v_n = row_count;
  v_count := v_count + v_n;

  perform app.log('Génération', 'Relances', v_count || ' relance(s) créée(s)');
  return v_count;
end;
$$;

-- Bulletins de paie du mois (administration)
-- Montant des heures supplémentaires du mois (Code du travail camerounais, décret n° 95/677) :
-- taux horaire = salaire de base / 173,33 h ; majoration de 20 % jusqu'à 8 h par semaine,
-- 30 % de 8 à 16 h, 40 % au-delà (barème hebdomadaire ramené au mois : 32 h puis 64 h).
create or replace function app.overtime_pay(p_base numeric, p_minutes integer)
returns numeric language sql immutable set search_path = '' as $$
  select round((p_base / 173.33) * (
           least(h, 32) * 1.2
         + least(greatest(h - 32, 0), 32) * 1.3
         + greatest(h - 64, 0) * 1.4) / 100) * 100
  from (select coalesce(p_minutes, 0) / 60.0 as h) x
$$;

create or replace function public.generate_payslips(p_period text)
returns integer language plpgsql security definer set search_path = '' as $$
declare v_n integer;
begin
  if not app.is_admin() then raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501'; end if;
  if p_period !~ '^\d{4}-\d{2}$' then raise exception 'Période de paie invalide' using errcode = 'P0001'; end if;
  with ot as (
    select a.employee_id, sum(a.overtime_minutes)::int as minutes
    from public.attendance a
    where to_char(a.date, 'YYYY-MM') = p_period and a.status in ('present', 'retard', 'mission')
    group by a.employee_id
  ), ins as (
    insert into public.payslips (employee_id, period, base_salary, overtime, bonuses, transport_allowance, housing_allowance, other_deductions, status)
    select e.id, p_period, e.base_salary, app.overtime_pay(e.base_salary, coalesce(ot.minutes, 0)), 0,
           case when e.base_salary < 300000 then 25000 else 40000 end,
           case when e.base_salary >= 400000 then round(e.base_salary * 0.15 / 1000) * 1000 else 0 end,
           0, 'brouillon'
    from public.employees e
    left join ot on ot.employee_id = e.id
    where e.status <> 'sorti' and e.hire_date <= (p_period || '-28')::date
    -- Bulletins encore en brouillon : heures supplémentaires recalculées
    on conflict (employee_id, period) do update set overtime = excluded.overtime
      where public.payslips.status = 'brouillon'
    returning (xmax = 0) as inserted
  )
  select count(*) filter (where inserted) into v_n from ins;
  perform app.log('Génération', 'Paie', v_n || ' bulletin(s) pour ' || p_period);
  return v_n;
end;
$$;

-- Notifications lues par l'utilisateur courant
create or replace function public.mark_notifications_read(p_ids text[] default null)
returns void language sql volatile security definer set search_path = '' as $$
  update public.notifications n
    set read_by = array_append(n.read_by, app.my_employee_id())
  where app.my_employee_id() is not null
    and not (app.my_employee_id() = any (n.read_by))
    and (p_ids is null or n.id = any (p_ids))
$$;

-- -----------------------------------------------------------------------------
-- Caisse
-- -----------------------------------------------------------------------------

-- Solde d'une caisse : entrées − sorties
create or replace function app.cash_balance(p_location text) returns numeric
language sql stable security definer set search_path = '' as $$
  select coalesce(sum(case when direction = 'entree' then amount else -amount end), 0)
  from public.cash_movements where location_id = p_location
$$;

-- Montant lisible : 1 250 000
create or replace function app.fmt_amount(p numeric) returns text
language sql immutable set search_path = '' as $$
  select replace(to_char(round(p), 'FM999,999,999,990'), ',', ' ')
$$;

-- Avant insertion : sens déduit du type, auteur, contrôles de saisie et de solde
create or replace function app.before_cash_movement() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_balance numeric;
begin
  new.direction := case when new.kind in ('vente', 'encaissement', 'avance', 'apport', 'autre_entree') then 'entree' else 'sortie' end;
  if (select auth.uid()) is null then return new; end if;
  new.user_id := coalesce(app.my_employee_id(), new.user_id);
  if new.kind = 'versement_banque' then
    if coalesce(trim(new.bank_name), '') = '' or new.deposit_mode is null then
      raise exception 'Indiquez la banque et le mode de versement' using errcode = 'P0001';
    end if;
  end if;
  if coalesce(trim(new.label), '') = '' then
    raise exception 'Le libellé de l''opération est obligatoire' using errcode = 'P0001';
  end if;
  -- Une sortie saisie en caisse ne peut pas dépasser l'argent disponible
  if new.kind in ('versement_banque', 'autre_sortie') then
    v_balance := app.cash_balance(new.location_id);
    if v_balance < new.amount then
      raise exception 'Solde de caisse insuffisant : % FCFA disponibles', app.fmt_amount(v_balance) using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists cash_movement_check on public.cash_movements;
create trigger cash_movement_check before insert on public.cash_movements for each row execute function app.before_cash_movement();

-- Après insertion : écritures des opérations saisies directement en caisse
-- (ventes, règlements et dépenses ont déjà leurs propres écritures)
-- Écriture d'une opération saisie directement en caisse
-- (ventes, règlements et dépenses ont déjà leurs propres écritures)
create or replace function app.cash_journal(m public.cash_movements) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if m.kind = 'versement_banque' then
    perform app.add_journal(m.date, 'CA', 'Versement banque ' || m.bank_name, coalesce(nullif(m.slip_number, ''), m.number), jsonb_build_array(
      jsonb_build_object('account', '521', 'label', 'Versement ' || m.bank_name, 'debit', m.amount, 'credit', 0),
      jsonb_build_object('account', '571', 'label', 'Caisse', 'debit', 0, 'credit', m.amount)));
  elsif m.kind = 'apport' then
    perform app.add_journal(m.date, 'CA', m.label, m.number, jsonb_build_array(
      jsonb_build_object('account', '571', 'label', 'Caisse', 'debit', m.amount, 'credit', 0),
      jsonb_build_object('account', '521', 'label', 'Approvisionnement de caisse', 'debit', 0, 'credit', m.amount)));
  elsif m.kind = 'autre_entree' then
    perform app.add_journal(m.date, 'CA', m.label, m.number, jsonb_build_array(
      jsonb_build_object('account', '571', 'label', 'Caisse', 'debit', m.amount, 'credit', 0),
      jsonb_build_object('account', '758', 'label', 'Produits divers', 'debit', 0, 'credit', m.amount)));
  elsif m.kind = 'autre_sortie' then
    perform app.add_journal(m.date, 'CA', m.label, m.number, jsonb_build_array(
      jsonb_build_object('account', '658', 'label', 'Charges diverses', 'debit', m.amount, 'credit', 0),
      jsonb_build_object('account', '571', 'label', 'Caisse', 'debit', 0, 'credit', m.amount)));
  end if;
end;
$$;

-- Retire l'écriture d'une opération saisie en caisse (avant modification ou suppression)
create or replace function app.delete_cash_journal(m public.cash_movements) returns void
language sql volatile security definer set search_path = '' as $$
  delete from public.journal_entries
  where journal = 'CA'
    and ((m.kind = 'versement_banque' and reference = coalesce(nullif(m.slip_number, ''), m.number) and label = 'Versement banque ' || m.bank_name)
      or (m.kind in ('apport', 'autre_entree', 'autre_sortie') and reference = m.number))
$$;

-- Après insertion : écriture de l'opération et trace dans le journal d'activité
create or replace function app.after_cash_movement() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then return new; end if;
  perform app.cash_journal(new);
  perform app.log('Caisse', 'Caisse', new.label || ' — ' || app.fmt_amount(new.amount) || ' FCFA');
  return new;
end;
$$;
drop trigger if exists cash_movement_journal on public.cash_movements;
create trigger cash_movement_journal after insert on public.cash_movements for each row execute function app.after_cash_movement();

-- Dépense payée directement en caisse (enregistrée « Payée », sort de la caisse)
create or replace function public.cash_expense(p jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_role text := app.my_role();
  v_location text := p ->> 'locationId';
  v_amount numeric := (p ->> 'amount')::numeric;
  v_balance numeric;
  v_number text;
begin
  if not (v_role = 'super_admin' or (v_role = 'caissiere' and v_location = app.my_location())) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if v_amount is null or v_amount <= 0 then
    raise exception 'Le montant doit être supérieur à 0' using errcode = 'P0001';
  end if;
  if coalesce(trim(p ->> 'description'), '') = '' or coalesce(trim(p ->> 'supplier'), '') = '' then
    raise exception 'Indiquez le motif de la dépense et le bénéficiaire' using errcode = 'P0001';
  end if;
  v_balance := app.cash_balance(v_location);
  if v_balance < v_amount then
    raise exception 'Solde de caisse insuffisant : % FCFA disponibles', app.fmt_amount(v_balance) using errcode = 'P0001';
  end if;
  insert into public.expenses (number, date, category, description, supplier, amount, payment_method, location_id, status, submitted_by, approved_by, has_receipt)
  values ('', coalesce((p ->> 'date')::date, (now() at time zone 'Africa/Douala')::date), coalesce(p ->> 'category', 'autres'),
          trim(p ->> 'description'), trim(p ->> 'supplier'), v_amount, 'especes', v_location, 'payee',
          app.my_employee_id(), app.my_employee_id(), coalesce((p ->> 'hasReceipt')::boolean, false))
  returning number into v_number;
  return v_number;
end;
$$;

-- -----------------------------------------------------------------------------
-- Caisse : modification et suppression par la caissière de la boutique (ou l'administration).
-- Les opérations saisies en caisse se corrigent ici ; une dépense se corrige par
-- update_expense / delete_expense ; ventes et règlements par leur document d'origine.
-- -----------------------------------------------------------------------------
create or replace function app.can_cash(p_location text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(app.is_admin() or (app.my_role() = 'caissiere' and p_location = app.my_location()), false)
$$;

create or replace function public.update_cash_movement(p_id text, p jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_old public.cash_movements;
  v_new public.cash_movements;
  v_balance numeric;
begin
  select * into v_old from public.cash_movements where id = p_id for update;
  if not found then raise exception 'Opération de caisse introuvable' using errcode = 'P0002'; end if;
  if not app.can_cash(v_old.location_id) then
    raise exception 'Accès refusé : seules la caissière de la boutique et l''administration modifient la caisse' using errcode = '42501';
  end if;
  if v_old.kind not in ('apport', 'autre_entree', 'versement_banque', 'autre_sortie') then
    raise exception '%', case v_old.kind
      when 'depense' then 'Modifiez la dépense ' || coalesce(v_old.reference, '') || ' : la caisse suivra'
      when 'avance' then 'Cette avance vient de la proforma ' || coalesce(v_old.reference, '') || ' : modifiez-la sur la proforma'
      else 'Cette opération vient d''une vente ou d''un règlement : modifiez le document d''origine' end using errcode = 'P0001';
  end if;
  v_new := v_old;
  v_new.kind := coalesce(p ->> 'kind', v_old.kind);
  if v_new.kind not in ('apport', 'autre_entree', 'versement_banque', 'autre_sortie') then
    raise exception 'Type d''opération invalide' using errcode = 'P0001';
  end if;
  v_new.direction := case when v_new.kind in ('apport', 'autre_entree') then 'entree' else 'sortie' end;
  v_new.date := coalesce((p ->> 'date')::date, v_old.date);
  v_new.amount := coalesce((p ->> 'amount')::numeric, v_old.amount);
  v_new.label := coalesce(nullif(trim(p ->> 'label'), ''), v_old.label);
  v_new.note := case when p ? 'note' then nullif(trim(p ->> 'note'), '') else v_old.note end;
  v_new.bank_name := case when v_new.kind = 'versement_banque' then coalesce(nullif(trim(p ->> 'bankName'), ''), v_old.bank_name) end;
  v_new.bank_account := case when v_new.kind = 'versement_banque' then nullif(trim(coalesce(p ->> 'bankAccount', v_old.bank_account)), '') end;
  v_new.deposit_mode := case when v_new.kind = 'versement_banque' then coalesce(p ->> 'depositMode', v_old.deposit_mode) end;
  v_new.slip_number := case when v_new.kind = 'versement_banque' then nullif(trim(coalesce(p ->> 'slipNumber', v_old.slip_number)), '') end;
  v_new.depositor := case when v_new.kind = 'versement_banque' then nullif(trim(coalesce(p ->> 'depositor', v_old.depositor)), '') end;

  if v_new.amount is null or v_new.amount <= 0 then
    raise exception 'Le montant doit être supérieur à 0' using errcode = 'P0001';
  end if;
  if v_new.kind = 'versement_banque' and (coalesce(v_new.bank_name, '') = '' or v_new.deposit_mode is null) then
    raise exception 'Indiquez la banque et le mode de versement' using errcode = 'P0001';
  end if;
  -- Une sortie ne peut pas dépasser l'argent disponible (hors l'opération modifiée)
  if v_new.direction = 'sortie' then
    v_balance := app.cash_balance(v_old.location_id) + case when v_old.direction = 'sortie' then v_old.amount else -v_old.amount end;
    if v_balance < v_new.amount then
      raise exception 'Solde de caisse insuffisant : % FCFA disponibles', app.fmt_amount(v_balance) using errcode = 'P0001';
    end if;
  end if;

  perform app.delete_cash_journal(v_old);
  update public.cash_movements set
    kind = v_new.kind, direction = v_new.direction, date = v_new.date, amount = v_new.amount, label = v_new.label, note = v_new.note,
    bank_name = v_new.bank_name, bank_account = v_new.bank_account, deposit_mode = v_new.deposit_mode,
    slip_number = v_new.slip_number, depositor = v_new.depositor
  where id = p_id
  returning * into v_new;
  perform app.cash_journal(v_new);
  perform app.log('Modification', 'Caisse', v_new.number || ' — ' || v_new.label || ' — ' || app.fmt_amount(v_new.amount) || ' FCFA');
end;
$$;

create or replace function public.delete_cash_movement(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_old public.cash_movements;
begin
  select * into v_old from public.cash_movements where id = p_id for update;
  if not found then raise exception 'Opération de caisse introuvable' using errcode = 'P0002'; end if;
  if not app.can_cash(v_old.location_id) then
    raise exception 'Accès refusé : seules la caissière de la boutique et l''administration modifient la caisse' using errcode = '42501';
  end if;
  if v_old.kind = 'depense' and v_old.expense_id is not null then
    perform public.delete_expense(v_old.expense_id);
    return;
  end if;
  if v_old.kind = 'avance' then
    raise exception 'Cette avance vient de la proforma % : retirez-la de la proforma', coalesce(v_old.reference, '') using errcode = 'P0001';
  end if;
  if v_old.kind not in ('apport', 'autre_entree', 'versement_banque', 'autre_sortie', 'depense') then
    raise exception 'Cette opération vient d''une vente ou d''un règlement : annulez ou modifiez le document d''origine' using errcode = 'P0001';
  end if;
  perform app.delete_cash_journal(v_old);
  delete from public.cash_movements where id = p_id;
  perform app.log('Suppression', 'Caisse', v_old.number || ' — ' || v_old.label || ' — ' || app.fmt_amount(v_old.amount) || ' FCFA');
end;
$$;

-- Dépense : la caissière de la boutique (ou l'administration) la modifie, même payée ;
-- la sortie de caisse et l'écriture suivent.
create or replace function public.update_expense(p_id text, p jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_old public.expenses;
  v_new public.expenses;
  v_cash public.cash_movements;
  v_balance numeric;
begin
  select * into v_old from public.expenses where id = p_id for update;
  if not found then raise exception 'Dépense introuvable' using errcode = 'P0002'; end if;
  v_new := v_old;
  v_new.date := coalesce((p ->> 'date')::date, v_old.date);
  v_new.category := coalesce(p ->> 'category', v_old.category);
  v_new.description := coalesce(nullif(trim(p ->> 'description'), ''), v_old.description);
  v_new.supplier := coalesce(nullif(trim(p ->> 'supplier'), ''), v_old.supplier);
  v_new.amount := coalesce((p ->> 'amount')::numeric, v_old.amount);
  v_new.payment_method := coalesce(p ->> 'paymentMethod', v_old.payment_method);
  v_new.location_id := coalesce(p ->> 'locationId', v_old.location_id);
  v_new.has_receipt := coalesce((p ->> 'hasReceipt')::boolean, v_old.has_receipt);
  if not (app.is_admin() or (app.can_cash(v_old.location_id) and app.can_cash(v_new.location_id))) then
    raise exception 'Accès refusé : seules la caissière de la boutique et l''administration modifient cette dépense' using errcode = '42501';
  end if;
  if v_new.amount is null or v_new.amount <= 0 then
    raise exception 'Le montant doit être supérieur à 0' using errcode = 'P0001';
  end if;
  if v_new.payment_method = 'credit' then
    raise exception 'Mode de paiement invalide pour une dépense' using errcode = 'P0001';
  end if;

  if v_old.status = 'payee' then
    select * into v_cash from public.cash_movements where expense_id = p_id and kind = 'depense' limit 1;
    -- Espèces : la nouvelle sortie doit tenir dans la caisse (l'ancienne y est remise)
    if v_new.payment_method = 'especes' then
      v_balance := app.cash_balance(v_new.location_id)
                   + case when v_cash.id is not null and v_cash.location_id = v_new.location_id then v_cash.amount else 0 end;
      if v_balance < v_new.amount then
        raise exception 'Solde de caisse insuffisant : % FCFA disponibles', app.fmt_amount(v_balance) using errcode = 'P0001';
      end if;
    end if;
    if v_cash.id is not null then
      if v_new.payment_method = 'especes' then
        update public.cash_movements set date = v_new.date, location_id = v_new.location_id, amount = v_new.amount,
          label = v_new.description, client_name = v_new.supplier, reference = v_old.number
        where id = v_cash.id;
      else
        delete from public.cash_movements where id = v_cash.id;
      end if;
    elsif v_new.payment_method = 'especes' then
      insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, expense_id)
      values ('', v_new.date, v_new.location_id, 'sortie', 'depense', v_new.amount, v_new.description, v_old.number, v_new.supplier, p_id);
    end if;
    -- Écriture d'achat / de trésorerie recalculée
    delete from public.journal_entries where reference = v_old.number and journal in ('AC', 'CA', 'BQ');
    perform app.add_journal(v_new.date,
      case when v_new.category = 'achats' then 'AC' when v_new.payment_method = 'especes' then 'CA' else 'BQ' end,
      v_new.description || ' — ' || v_new.supplier, v_old.number, jsonb_build_array(
        jsonb_build_object('account', app.expense_account(v_new.category), 'label', v_new.description, 'debit', v_new.amount, 'credit', 0),
        jsonb_build_object('account', app.treasury_account(v_new.payment_method), 'label', 'Paiement', 'debit', 0, 'credit', v_new.amount)));
  end if;

  perform set_config('app.expense_edit', 'on', true);
  update public.expenses set
    date = v_new.date, category = v_new.category, description = v_new.description, supplier = v_new.supplier,
    amount = v_new.amount, payment_method = v_new.payment_method, location_id = v_new.location_id, has_receipt = v_new.has_receipt
  where id = p_id;
  perform set_config('app.expense_edit', 'off', true);
  perform app.log('Modification', 'Dépenses', v_old.number || ' — ' || app.fmt_amount(v_new.amount) || ' FCFA');
end;
$$;

-- Supprime une dépense ; payée, sa sortie de caisse et son écriture disparaissent avec elle
create or replace function public.delete_expense(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_old public.expenses;
begin
  select * into v_old from public.expenses where id = p_id for update;
  if not found then raise exception 'Dépense introuvable' using errcode = 'P0002'; end if;
  if not (app.can_cash(v_old.location_id)
          or (v_old.status = 'en_attente' and v_old.submitted_by = app.my_employee_id())) then
    raise exception 'Accès refusé : seules la caissière de la boutique et l''administration suppriment cette dépense' using errcode = '42501';
  end if;
  delete from public.cash_movements where expense_id = p_id and kind = 'depense';
  if v_old.status = 'payee' then
    delete from public.journal_entries where reference = v_old.number and journal in ('AC', 'CA', 'BQ');
  end if;
  delete from public.expenses where id = p_id;
  perform app.log('Suppression', 'Dépenses', v_old.number || ' — ' || app.fmt_amount(v_old.amount) || ' FCFA');
end;
$$;

-- -----------------------------------------------------------------------------
-- Inventaires
-- Création (photo du stock théorique), comptage, validation (ajustements des
-- écarts tracés comme mouvements de stock), annulation.
-- -----------------------------------------------------------------------------

-- Qui peut inventorier un site : administration et gestionnaire de stock partout,
-- magasinier sur son site d'affectation
create or replace function app.can_inventory(p_location text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(app.my_role() in ('super_admin', 'gestionnaire_stock')
                  or (app.my_role() = 'magasinier' and p_location = app.my_location()), false)
$$;

create or replace function public.create_inventory(p jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_location text := p ->> 'locationId';
  v_scope text := coalesce(p ->> 'scope', 'stock');
  v_category text := nullif(p ->> 'categoryId', '');
  v_inv public.inventories;
  v_count integer;
begin
  if not app.can_inventory(v_location) then
    raise exception 'Accès refusé : vous ne pouvez pas inventorier ce site' using errcode = '42501';
  end if;
  if not exists (select 1 from public.shops where id = v_location) and not exists (select 1 from public.warehouses where id = v_location) then
    raise exception 'Site introuvable' using errcode = 'P0002';
  end if;
  if coalesce(trim(p ->> 'label'), '') = '' then
    raise exception 'Donnez un intitulé à l''inventaire' using errcode = 'P0001';
  end if;
  if v_scope = 'category' and v_category is null then
    raise exception 'Choisissez la catégorie à inventorier' using errcode = 'P0001';
  end if;
  insert into public.inventories (number, location_id, date, label, scope, category_id, note, created_by)
  values ('', v_location, coalesce((p ->> 'date')::date, (now() at time zone 'Africa/Douala')::date), trim(p ->> 'label'),
          v_scope, v_category, nullif(trim(p ->> 'note'), ''), app.my_employee_id())
  returning * into v_inv;

  insert into public.inventory_lines (inventory_id, product_id, expected)
  select v_inv.id, pr.id, coalesce(sl.quantity, 0)
  from public.products pr
  left join public.stock_levels sl on sl.product_id = pr.id and sl.location_id = v_location
  where case v_scope
    when 'stock' then sl.id is not null
    when 'category' then pr.status = 'actif' and pr.category_id = v_category
    when 'selection' then pr.id in (select jsonb_array_elements_text(coalesce(p -> 'productIds', '[]'::jsonb)))
    else pr.status = 'actif'
  end;
  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception 'Aucun produit à inventorier pour ce choix' using errcode = 'P0001';
  end if;
  perform app.log('Création', 'Inventaire', v_inv.number || ' — ' || v_inv.label || ' (' || v_count || ' produits)');
  return v_inv.id;
end;
$$;

-- Enregistre les quantités comptées (un produit absent de la fiche y est ajouté)
create or replace function public.save_inventory_counts(p_id text, p_lines jsonb)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_inv public.inventories;
  v_line jsonb;
  v_n integer := 0;
  v_counted integer;
begin
  select * into v_inv from public.inventories where id = p_id for update;
  if not found then raise exception 'Inventaire introuvable' using errcode = 'P0002'; end if;
  if not app.can_inventory(v_inv.location_id) then
    raise exception 'Accès refusé : vous ne pouvez pas inventorier ce site' using errcode = '42501';
  end if;
  if v_inv.status <> 'en_cours' then
    raise exception 'Cet inventaire est clôturé : il ne peut plus être modifié' using errcode = 'P0001';
  end if;
  for v_line in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    v_counted := case when v_line ? 'counted' and v_line ->> 'counted' is not null then (v_line ->> 'counted')::integer end;
    if v_counted is not null and v_counted < 0 then
      raise exception 'Une quantité comptée ne peut pas être négative' using errcode = 'P0001';
    end if;
    insert into public.inventory_lines (inventory_id, product_id, expected, counted, comment, counted_at)
    values (v_inv.id, v_line ->> 'productId',
            coalesce((select sl.quantity from public.stock_levels sl where sl.product_id = v_line ->> 'productId' and sl.location_id = v_inv.location_id), 0),
            v_counted, nullif(trim(v_line ->> 'comment'), ''), case when v_counted is not null then now() at time zone 'Africa/Douala' end)
    on conflict (inventory_id, product_id) do update
      set counted = excluded.counted, comment = excluded.comment, counted_at = excluded.counted_at;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$$;

-- Validation : le stock de chaque produit compté est aligné sur le comptage.
-- L'écart est calculé avec le stock réel au moment de la validation (ventes
-- et réceptions faites pendant le comptage comprises). Les lignes non comptées
-- sont laissées telles quelles.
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

create or replace function public.cancel_inventory(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_inv public.inventories;
begin
  select * into v_inv from public.inventories where id = p_id for update;
  if not found then raise exception 'Inventaire introuvable' using errcode = 'P0002'; end if;
  if not app.can_inventory(v_inv.location_id) then
    raise exception 'Accès refusé : vous ne pouvez pas annuler cet inventaire' using errcode = '42501';
  end if;
  if v_inv.status <> 'en_cours' then
    raise exception 'Seul un inventaire en cours peut être annulé' using errcode = 'P0001';
  end if;
  update public.inventories set status = 'annule' where id = p_id;
  perform app.log('Annulation', 'Inventaire', v_inv.number);
end;
$$;

-- -----------------------------------------------------------------------------
-- Factures : modification et suppression (administration, caissière de la boutique)
-- -----------------------------------------------------------------------------
create or replace function app.can_bill(p_boutique text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(app.is_admin() or (app.my_role() = 'caissiere' and p_boutique = app.my_location()), false)
$$;

-- Lignes d'un document réduites aux produits et quantités (comparaison avec la vente d'origine)
create or replace function app.item_quantities(p_items jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_array(coalesce(i ->> 'productId', ''), (i ->> 'quantity')::numeric)
                            order by coalesce(i ->> 'productId', ''), (i ->> 'quantity')::numeric), '[]'::jsonb)
  from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
$$;

-- Modifie une facture non annulée. Une facture émise reste émise : son statut suit
-- les encaissements et son écriture de vente est recalculée.
create or replace function public.update_invoice(p_id text, p jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_old public.invoices;
  v_new public.invoices;
  v_total numeric;
  v_status text;
begin
  select * into v_old from public.invoices where id = p_id for update;
  if not found then
    raise exception 'Facture introuvable' using errcode = 'P0001';
  end if;
  if not app.can_bill(v_old.boutique_id) or not app.can_bill(coalesce(p ->> 'boutiqueId', v_old.boutique_id)) then
    raise exception 'Accès refusé : vous ne pouvez pas modifier cette facture' using errcode = '42501';
  end if;
  if v_old.status = 'annulee' then
    raise exception 'Une facture annulée ne peut plus être modifiée' using errcode = 'P0001';
  end if;
  if v_old.sale_id is not null and app.item_quantities(p -> 'items') <> app.item_quantities(v_old.items) then
    raise exception 'Les produits et quantités viennent de la vente % : annulez la vente pour les corriger',
      (select number from public.sales where id = v_old.sale_id) using errcode = 'P0001';
  end if;
  select total into v_total from app.doc_totals(p -> 'items');
  if v_old.amount_paid > v_total then
    raise exception 'Le nouveau total (% FCFA) est inférieur au montant déjà encaissé (% FCFA)',
      app.fmt_amount(v_total), app.fmt_amount(v_old.amount_paid) using errcode = 'P0001';
  end if;
  v_status := case
    when v_old.status = 'brouillon' then case when p ->> 'status' = 'emise' then 'emise' else 'brouillon' end
    when v_old.amount_paid > 0 and v_old.amount_paid >= v_total then 'payee'
    when v_old.amount_paid > 0 then 'partielle'
    else 'emise' end;

  update public.invoices set
    client_id = coalesce(p ->> 'clientId', client_id),
    boutique_id = coalesce(p ->> 'boutiqueId', boutique_id),
    date = coalesce((p ->> 'date')::date, date),
    due_date = coalesce((p ->> 'dueDate')::date, due_date),
    items = coalesce(p -> 'items', items),
    notes = nullif(p ->> 'notes', ''),
    -- Mode de livraison : choisi tant que la facture est en brouillon
    delivery_mode = case when v_old.status = 'brouillon' and v_old.sale_id is null
                         then coalesce(p ->> 'deliveryMode', delivery_mode) else delivery_mode end,
    status = v_status
  where id = p_id
  returning * into v_new;

  -- Facture déjà émise : l'écriture de vente est remplacée (une émission depuis le brouillon passe par le déclencheur)
  if v_old.status <> 'brouillon' then
    delete from public.journal_entries where journal = 'VE' and reference = v_old.number;
    perform app.add_journal(v_new.date, 'VE', 'Facture ' || v_new.number, v_new.number, jsonb_build_array(
      jsonb_build_object('account', '411', 'label', 'Client — ' || v_new.number, 'debit', v_total, 'credit', 0),
      jsonb_build_object('account', '701', 'label', 'Ventes de marchandises', 'debit', 0, 'credit', v_total)
    ));
  end if;
  perform app.log('Modification', 'Facturation', 'Facture ' || v_new.number);
end;
$$;

-- Supprime une facture et ce qui en découle : règlements, écritures, relances.
-- Les espèces encaissées sortent de la caisse par une opération d'annulation (le brouillard n'est jamais réécrit).
create or replace function public.delete_invoice(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_inv public.invoices;
  v_cash numeric;
begin
  select * into v_inv from public.invoices where id = p_id for update;
  if not found then
    raise exception 'Facture introuvable' using errcode = 'P0001';
  end if;
  if not app.can_bill(v_inv.boutique_id) then
    raise exception 'Accès refusé : vous ne pouvez pas supprimer cette facture' using errcode = '42501';
  end if;
  -- La vente porte le stock et la caisse de cette facture : c'est elle qu'on annule
  if v_inv.sale_id is not null then
    raise exception 'Cette facture provient de la vente % : annulez la vente plutôt que de supprimer la facture',
      (select number from public.sales where id = v_inv.sale_id) using errcode = 'P0001';
  end if;

  select coalesce(sum(c.amount), 0) into v_cash
  from public.cash_movements c join public.payments pm on pm.id = c.payment_id
  where pm.invoice_id = p_id and c.direction = 'entree';
  if v_cash > 0 and v_inv.status <> 'annulee' then
    insert into public.cash_movements (number, location_id, direction, kind, amount, label, reference)
    values ('', v_inv.boutique_id, 'sortie', 'annulation', v_cash, 'Suppression de la facture ' || v_inv.number, v_inv.number);
  end if;

  delete from public.journal_entries
  where (journal = 'VE' and reference = v_inv.number) or label = 'Règlement ' || v_inv.number;
  delete from public.followups where target_type = 'facture' and target_id = p_id;
  update public.quotes set invoice_id = null where invoice_id = p_id;
  delete from public.invoices where id = p_id; -- règlements supprimés en cascade
  perform app.log('Suppression', 'Facturation', 'Facture ' || v_inv.number);
end;
$$;

-- Proforma supprimée : ses relances disparaissent avec elle
create or replace function app.on_quote_deleted() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.followups where target_type = 'devis' and target_id = old.id;
  return old;
end;
$$;
drop trigger if exists quote_deleted on public.quotes;
create trigger quote_deleted after delete on public.quotes for each row execute function app.on_quote_deleted();

-- -----------------------------------------------------------------------------
-- Fiche produit : stock et seuil d'alerte renseignés site par site.
-- p_levels : [{ locationId, quantity, minStock }] (minStock vide : seuil du produit).
-- Chaque écart de quantité est tracé par un mouvement « ajustement ».
-- -----------------------------------------------------------------------------
create or replace function public.set_product_stock(p_product text, p_levels jsonb)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_level jsonb;
  v_location text;
  v_quantity integer;
  v_min integer;
  v_current integer;
  v_count integer := 0;
begin
  if not exists (select 1 from public.products where id = p_product) then
    raise exception 'Produit introuvable' using errcode = 'P0001';
  end if;
  for v_level in select * from jsonb_array_elements(coalesce(p_levels, '[]'::jsonb)) loop
    v_location := v_level ->> 'locationId';
    v_quantity := (v_level ->> 'quantity')::integer;
    v_min := nullif(v_level ->> 'minStock', '')::integer;
    if not app.can_inventory(v_location) then
      raise exception 'Accès refusé : vous ne pouvez pas modifier le stock de ce site' using errcode = '42501';
    end if;
    if not exists (select 1 from public.shops where id = v_location) and not exists (select 1 from public.warehouses where id = v_location) then
      raise exception 'Site introuvable' using errcode = 'P0001';
    end if;
    if v_quantity is null or v_quantity < 0 or v_min < 0 then
      raise exception 'Quantité et seuil doivent être positifs' using errcode = 'P0001';
    end if;
    select quantity into v_current from public.stock_levels where product_id = p_product and location_id = v_location;
    if v_quantity <> coalesce(v_current, 0) then
      insert into public.stock_movements (product_id, type, quantity, to_location_id, reason)
      values (p_product, 'ajustement', v_quantity - coalesce(v_current, 0), v_location, 'Mise à jour depuis la fiche produit');
      v_count := v_count + 1;
    end if;
    -- Valeur saisie appliquée telle quelle (le mouvement ci-dessus l'a déjà répercutée)
    insert into public.stock_levels (product_id, location_id, quantity, min_stock)
    values (p_product, v_location, v_quantity, v_min)
    on conflict (product_id, location_id) do update set quantity = excluded.quantity, min_stock = excluded.min_stock;
  end loop;
  return v_count;
end;
$$;

-- -----------------------------------------------------------------------------
-- Compteurs de la barre latérale (une requête légère au lieu de 7 tables).
-- SECURITY INVOKER : les politiques RLS de l'appelant s'appliquent.
-- -----------------------------------------------------------------------------
create or replace function public.nav_counters()
returns jsonb language sql stable security invoker set search_path = '' as $$
  with today as (select (now() at time zone 'Africa/Douala')::date as d)
  select jsonb_build_object(
    'leaves', (select count(*) from public.leaves where status = 'en_attente'),
    'invoices', (select count(*) from public.invoices, today
                 where status in ('emise', 'partielle') and due_date < today.d),
    'stock', (select count(*) from public.stock_levels l join public.products p on p.id = l.product_id
              where l.quantity <= coalesce(l.min_stock, p.min_stock)),
    'expenses', (select count(*) from public.expenses where status = 'en_attente'),
    'followups', (select count(*) from public.followups, today
                  where status in ('a_faire', 'reporte') and due_date <= today.d)
  )
$$;

-- -----------------------------------------------------------------------------
-- Mise en service : rattache un utilisateur Auth existant comme super administrateur
-- Usage (éditeur SQL) : select app.bootstrap_admin('prenom.nom@pardier.com', 'Prénom', 'Nom');
-- -----------------------------------------------------------------------------
create or replace function app.bootstrap_admin(p_email text, p_first_name text, p_last_name text)
returns text language plpgsql security definer set search_path = '' as $$
declare v_uid uuid; v_id text;
begin
  select id into v_uid from auth.users where lower(email) = lower(p_email);
  if v_uid is null then
    raise exception 'Créez d''abord l''utilisateur % dans Authentication > Users', p_email;
  end if;
  insert into public.employees (user_id, matricule, first_name, last_name, gender, email, phone, hire_date, department, position,
                                contract_type, base_salary, location_id, status, role)
  values (v_uid, '', p_first_name, p_last_name, 'H', lower(p_email), '', current_date, 'direction', 'Directeur général',
          'cdi', 0, 'siege', 'actif', 'super_admin')
  on conflict (email) do update set user_id = excluded.user_id, role = 'super_admin', status = 'actif'
  returning id into v_id;
  return v_id;
end;
$$;

-- -----------------------------------------------------------------------------
-- Avances de proforma : enregistrées dès leur réception.
-- Chaque avance passe en écriture (trésorerie / 4191 avances clients) et, en espèces,
-- entre dans la caisse choisie. À la facturation, elle devient un règlement de la facture
-- qui solde le 4191 contre le 411 sans toucher à nouveau la caisse.
-- -----------------------------------------------------------------------------
create or replace function app.advance_method(p_method text) returns text
language sql immutable set search_path = '' as $$
  select case when p_method in ('especes', 'mobile_money', 'carte', 'virement', 'cheque') then p_method else 'especes' end
$$;

-- Caisse d'une avance : celle choisie, sinon la boutique du commercial, sinon la première
create or replace function app.advance_shop(p_owner text, p_shop text) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select s.id from public.shops s where s.id = p_shop),
    (select s.id from public.shops s join public.employees e on e.location_id = s.id where e.id = p_owner),
    (select s.id from public.shops s order by s.code limit 1))
$$;

create or replace function app.clear_quote_advances(p_quote_id text, p_number text) returns void
language sql volatile security definer set search_path = '' as $$
  delete from public.cash_movements where quote_id = p_quote_id and kind = 'avance';
  delete from public.journal_entries where journal in ('CA', 'BQ') and reference = p_number and label = 'Avance proforma ' || p_number;
$$;

create or replace function app.post_quote_advances(q public.quotes) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_adv jsonb;
  v_amount numeric;
  v_method text;
  v_date date;
  v_label text;
  v_client text;
begin
  select c.name into v_client from public.clients c where c.id = q.client_id;
  for v_adv in select * from jsonb_array_elements(coalesce(q.advances, '[]'::jsonb)) loop
    v_amount := coalesce((v_adv ->> 'amount')::numeric, 0);
    continue when v_amount <= 0;
    v_method := app.advance_method(v_adv ->> 'method');
    v_date := coalesce((v_adv ->> 'date')::date, q.date);
    v_label := coalesce(nullif(trim(v_adv ->> 'label'), ''), 'Avance client');
    perform app.add_journal(v_date, case when v_method = 'especes' then 'CA' else 'BQ' end, 'Avance proforma ' || q.number, q.number,
      jsonb_build_array(
        jsonb_build_object('account', app.treasury_account(v_method), 'label', v_label, 'debit', v_amount, 'credit', 0),
        jsonb_build_object('account', '4191', 'label', 'Avance client — ' || coalesce(v_client, q.number), 'debit', 0, 'credit', v_amount)));
    if v_method = 'especes' then
      insert into public.cash_movements (number, date, location_id, direction, kind, amount, label, reference, client_name, quote_id)
      values ('', v_date, app.advance_shop(q.owner_id, v_adv ->> 'boutiqueId'), 'entree', 'avance', v_amount,
              'Avance proforma ' || q.number || ' — ' || v_label, q.number, v_client, q.id);
    end if;
  end loop;
end;
$$;

-- Une proforma facturée garde ses avances : elles sont devenues des règlements de la facture
create or replace function app.guard_quote_advances() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.invoice_id is not null and new.advances is distinct from old.advances then
    raise exception 'Les avances de la proforma % sont déjà reprises sur sa facture : enregistrez tout nouveau versement comme règlement de la facture',
      old.number using errcode = 'P0001';
  end if;
  return new;
end;
$$;
drop trigger if exists quote_advances_guard on public.quotes;
create trigger quote_advances_guard before update of advances on public.quotes
  for each row execute function app.guard_quote_advances();

-- Avances saisies, modifiées ou retirées → caisse et écritures refaites
create or replace function app.on_quote_advances() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    -- Proforma non facturée supprimée : ses avances sortent de la caisse et des écritures
    if old.invoice_id is null then perform app.clear_quote_advances(old.id, old.number); end if;
    return old;
  end if;
  if new.invoice_id is not null then return new; end if;
  if tg_op = 'UPDATE' then
    if new.advances is not distinct from old.advances and new.number = old.number and new.client_id = old.client_id then
      return new;
    end if;
    perform app.clear_quote_advances(old.id, old.number);
  end if;
  perform app.post_quote_advances(new);
  return new;
end;
$$;
drop trigger if exists quote_advances on public.quotes;
create trigger quote_advances after insert or update of advances, number, client_id on public.quotes
  for each row execute function app.on_quote_advances();
-- Avant suppression : la caisse est retrouvée par son lien à la proforma (remis à vide ensuite)
drop trigger if exists quote_advances_deleted on public.quotes;
create trigger quote_advances_deleted before delete on public.quotes
  for each row execute function app.on_quote_advances();

-- -----------------------------------------------------------------------------
-- Bons de livraison. Une facture « livraisons » ne sort rien du stock à l'émission :
-- chaque bon sort ses quantités (au plus le reste à livrer) du stock de la boutique
-- de la facture, à sa date. Supprimer un bon rend le stock.
-- -----------------------------------------------------------------------------
drop trigger if exists number_delivery_notes on public.delivery_notes;
create trigger number_delivery_notes before insert on public.delivery_notes
  for each row execute function app.assign_number('delivery', 'number');

-- Quantités déjà livrées d'une facture, par produit
create or replace function app.delivered_quantities(p_invoice text)
returns table (product_id text, quantity integer)
language sql stable security definer set search_path = '' as $$
  select i ->> 'productId', sum((i ->> 'quantity')::numeric)::integer
  from public.delivery_notes d, jsonb_array_elements(d.items) i
  where d.invoice_id = p_invoice
  group by 1
$$;

-- Une facture déjà livrée (même en partie) garde sa boutique, n'est pas annulée,
-- et ses quantités ne descendent pas sous ce qui est livré.
create or replace function app.guard_invoice_delivery() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  if new.delivery_mode is distinct from old.delivery_mode and old.status <> 'brouillon' then
    raise exception 'Le mode de livraison de la facture % ne change plus après son émission', old.number using errcode = 'P0001';
  end if;
  if new.sale_id is not null and new.delivery_mode = 'livraisons' then
    raise exception 'La facture d''une vente est livrée par la vente' using errcode = 'P0001';
  end if;
  if not exists (select 1 from public.delivery_notes d where d.invoice_id = old.id) then return new; end if;
  if new.status = 'annulee' and old.status <> 'annulee' then
    raise exception 'La facture % a des bons de livraison : supprimez-les avant de l''annuler', old.number using errcode = 'P0001';
  end if;
  if new.boutique_id <> old.boutique_id then
    raise exception 'La facture % est déjà livrée depuis sa boutique : sa boutique ne change plus', old.number using errcode = 'P0001';
  end if;
  for r in
    select d.product_id, d.quantity as delivered, coalesce(n.quantity, 0) as ordered, p.name
    from app.delivered_quantities(old.id) d
    left join app.invoice_stock_lines(new.items) n on n.product_id = d.product_id
    left join public.products p on p.id = d.product_id
    where coalesce(n.quantity, 0) < d.quantity
    limit 1
  loop
    raise exception '% : % déjà livré(s), la facture ne peut pas en prévoir moins', coalesce(r.name, r.product_id), r.delivered using errcode = 'P0001';
  end loop;
  return new;
end;
$$;
drop trigger if exists invoice_delivery_guard on public.invoices;
create trigger invoice_delivery_guard before update on public.invoices
  for each row execute function app.guard_invoice_delivery();

create or replace function app.guard_invoice_delivery_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.delivery_notes d where d.invoice_id = old.id) then
    raise exception 'La facture % a des bons de livraison : supprimez-les avant de supprimer la facture', old.number using errcode = 'P0001';
  end if;
  return old;
end;
$$;
drop trigger if exists invoice_delivery_delete on public.invoices;
create trigger invoice_delivery_delete before delete on public.invoices
  for each row execute function app.guard_invoice_delivery_delete();

-- Nouveau bon de livraison : { invoiceId, date, items: [{ productId, quantity }], receivedBy, note }
create or replace function public.create_delivery(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_inv public.invoices;
  v_note public.delivery_notes;
  v_items jsonb;
  v_date date := coalesce((p ->> 'date')::date, (now() at time zone 'Africa/Douala')::date);
  r record;
begin
  select * into v_inv from public.invoices where id = p ->> 'invoiceId' for update;
  if not found then raise exception 'Facture introuvable' using errcode = 'P0002'; end if;
  if not app.can_bill(v_inv.boutique_id) then
    raise exception 'Accès refusé : vous ne pouvez pas livrer cette facture' using errcode = '42501';
  end if;
  if v_inv.delivery_mode <> 'livraisons' then
    raise exception 'La facture % sort ses produits du stock à l''émission : elle n''a pas de bon de livraison', v_inv.number using errcode = 'P0001';
  end if;
  if v_inv.sale_id is not null then
    raise exception 'La facture % est livrée par sa vente', v_inv.number using errcode = 'P0001';
  end if;
  if v_inv.status = 'brouillon' then
    raise exception 'Émettez la facture % avant de la livrer', v_inv.number using errcode = 'P0001';
  end if;
  if v_inv.status = 'annulee' then
    raise exception 'La facture % est annulée', v_inv.number using errcode = 'P0001';
  end if;
  if v_date < v_inv.date then
    raise exception 'La livraison ne peut pas précéder la facture (%)', to_char(v_inv.date, 'DD/MM/YYYY') using errcode = 'P0001';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('productId', x.product_id, 'quantity', x.quantity) order by x.product_id), '[]'::jsonb)
  into v_items
  from (select i ->> 'productId' as product_id, sum((i ->> 'quantity')::numeric)::integer as quantity
        from jsonb_array_elements(coalesce(p -> 'items', '[]'::jsonb)) i
        where coalesce(i ->> 'productId', '') <> '' and coalesce((i ->> 'quantity')::numeric, 0) > 0
        group by 1) x;
  if v_items = '[]'::jsonb then
    raise exception 'Indiquez au moins une quantité à livrer' using errcode = 'P0001';
  end if;
  for r in
    select (i ->> 'productId') as product_id, (i ->> 'quantity')::integer as quantity,
           coalesce(f.quantity, 0) - coalesce(d.quantity, 0) as remaining, pr.name
    from jsonb_array_elements(v_items) i
    left join app.invoice_stock_lines(v_inv.items) f on f.product_id = i ->> 'productId'
    left join app.delivered_quantities(v_inv.id) d on d.product_id = i ->> 'productId'
    left join public.products pr on pr.id = i ->> 'productId'
  loop
    if r.quantity > r.remaining then
      raise exception '% : reste % à livrer sur la facture', coalesce(r.name, r.product_id), greatest(r.remaining, 0) using errcode = 'P0001';
    end if;
  end loop;

  insert into public.delivery_notes (number, invoice_id, date, location_id, items, received_by, note, user_id)
  values ('', v_inv.id, v_date, v_inv.boutique_id, v_items, nullif(trim(p ->> 'receivedBy'), ''), nullif(trim(p ->> 'note'), ''),
          app.my_employee_id())
  returning * into v_note;
  insert into public.stock_movements (product_id, type, quantity, from_location_id, reason, reference, date)
  select i ->> 'productId', 'sortie', (i ->> 'quantity')::integer, v_inv.boutique_id, 'Livraison ' || v_note.number, v_inv.number, app.at_date(v_date)
  from jsonb_array_elements(v_items) i;
  perform app.log('Livraison', 'Facturation', v_note.number || ' — facture ' || v_inv.number);
  return to_jsonb(v_note);
end;
$$;

-- Bon de livraison supprimé : ses quantités reviennent en stock (date du jour)
create or replace function public.delete_delivery(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_note public.delivery_notes;
  v_inv public.invoices;
begin
  select * into v_note from public.delivery_notes where id = p_id for update;
  if not found then raise exception 'Bon de livraison introuvable' using errcode = 'P0002'; end if;
  select * into v_inv from public.invoices where id = v_note.invoice_id for update;
  if not app.can_bill(v_inv.boutique_id) then
    raise exception 'Accès refusé : vous ne pouvez pas modifier les livraisons de cette facture' using errcode = '42501';
  end if;
  insert into public.stock_movements (product_id, type, quantity, to_location_id, reason, reference, date)
  select i ->> 'productId', 'entree', (i ->> 'quantity')::integer, v_note.location_id, 'Annulation livraison ' || v_note.number, v_inv.number,
         app.at_date(null)
  from jsonb_array_elements(v_note.items) i
  where exists (select 1 from public.products pr where pr.id = i ->> 'productId');
  delete from public.delivery_notes where id = p_id;
  perform app.log('Suppression', 'Facturation', v_note.number || ' — facture ' || v_inv.number);
end;
$$;

-- -----------------------------------------------------------------------------
-- Droits d'exécution
-- -----------------------------------------------------------------------------
revoke all on all functions in schema app from public, anon, authenticated;
grant usage on schema app to authenticated;
grant execute on function app.my_employee_id(), app.my_role(), app.my_location(), app.is_admin() to authenticated;

revoke all on function public.employee_directory(), public.create_sale(jsonb, boolean), public.cancel_sale(text), public.update_sale(text, jsonb),
  public.convert_quote_to_invoice(text, text, text), public.convert_prospect(text), public.complete_followup(text, text, date, text),
  public.generate_followups(), public.generate_payslips(text), public.mark_notifications_read(text[]), public.nav_counters(), public.cash_expense(jsonb),
  public.update_cash_movement(text, jsonb), public.delete_cash_movement(text), public.update_expense(text, jsonb), public.delete_expense(text),
  public.create_inventory(jsonb), public.save_inventory_counts(text, jsonb), public.validate_inventory(text), public.cancel_inventory(text),
  public.set_product_stock(text, jsonb), public.update_invoice(text, jsonb), public.delete_invoice(text),
  public.create_delivery(jsonb), public.delete_delivery(text) from public, anon;
grant execute on function public.employee_directory(), public.create_sale(jsonb, boolean), public.cancel_sale(text), public.update_sale(text, jsonb),
  public.convert_quote_to_invoice(text, text, text), public.convert_prospect(text), public.complete_followup(text, text, date, text),
  public.generate_followups(), public.generate_payslips(text), public.mark_notifications_read(text[]), public.nav_counters(), public.cash_expense(jsonb),
  public.update_cash_movement(text, jsonb), public.delete_cash_movement(text), public.update_expense(text, jsonb), public.delete_expense(text),
  public.create_inventory(jsonb), public.save_inventory_counts(text, jsonb), public.validate_inventory(text), public.cancel_inventory(text),
  public.set_product_stock(text, jsonb), public.update_invoice(text, jsonb), public.delete_invoice(text),
  public.create_delivery(jsonb), public.delete_delivery(text) to authenticated;
