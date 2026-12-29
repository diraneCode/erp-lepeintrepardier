-- =============================================================================
-- Le Peintre Pardier ERP — 13 · Avances de proforma en caisse et bons de livraison
-- Mise à jour autonome (déjà incluse dans 01, 02 et 03) : à exécuter seule dans
-- l'éditeur SQL de Supabase, après 12. Ré-exécutable sans risque.
--  • Une avance saisie sur une proforma entre tout de suite en caisse (espèces) et en
--    comptabilité (trésorerie / 4191 avances clients). À la facturation, elle devient un
--    règlement de la facture qui solde le 4191 sans toucher la caisse une seconde fois.
--    Les avances des proformas non facturées déjà saisies sont enregistrées par ce script.
--  • Une facture peut être livrée en plusieurs fois (chantier) : le stock sort alors à
--    chaque bon de livraison, et non à l'émission de la facture.
-- =============================================================================
begin;

-- ----------------------------------------------------------------------------- Schéma
alter table public.cash_movements add column if not exists quote_id text references public.quotes (id) on delete set null;
create index if not exists cash_movements_quote_idx on public.cash_movements (quote_id) where quote_id is not null;
alter table public.cash_movements drop constraint if exists cash_movements_kind_check;
alter table public.cash_movements add constraint cash_movements_kind_check
  check (kind in ('vente', 'encaissement', 'avance', 'apport', 'autre_entree', 'depense', 'versement_banque', 'annulation', 'autre_sortie'));

-- Vrai pour un règlement repris d'une avance de proforma : l'argent est déjà entré (caisse, 4191)
alter table public.payments add column if not exists from_advance boolean not null default false;

-- Facture livrée en plusieurs fois (chantier) : le stock sort à chaque bon de livraison,
-- et non à l'émission de la facture.
alter table public.invoices add column if not exists delivery_mode text not null default 'immediate'
  check (delivery_mode in ('immediate', 'livraisons'));

-- Bons de livraison d'une facture : chaque bon sort ses quantités du stock de la boutique
-- de la facture, à sa date. Écritures uniquement par create_delivery / delete_delivery.
create table if not exists public.delivery_notes (
  id text primary key default gen_random_uuid()::text,
  number text not null unique,
  invoice_id text not null references public.invoices (id) on delete restrict,
  date date not null default ((now() at time zone 'Africa/Douala')::date),
  created_at timestamp not null default (now() at time zone 'Africa/Douala'),
  location_id text not null,
  -- [{ productId, quantity }]
  items jsonb not null default '[]'::jsonb,
  received_by text,
  note text,
  user_id text
);
create index if not exists delivery_notes_invoice_idx on public.delivery_notes (invoice_id, date);

alter table public.delivery_notes enable row level security;
grant select, insert, update, delete on public.delivery_notes to authenticated;
drop policy if exists delivery_notes_select on public.delivery_notes;
create policy delivery_notes_select on public.delivery_notes for select to authenticated
  using (exists (select 1 from public.invoices i where i.id = delivery_notes.invoice_id));

-- ----------------------------------------------------------------------------- Numérotation (BL-AAAA-00001)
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

-- ----------------------------------------------------------------------------- Stock des factures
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

-- ----------------------------------------------------------------------------- Règlements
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

-- ----------------------------------------------------------------------------- Modification de facture (mode de livraison en brouillon)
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

-- ----------------------------------------------------------------------------- Caisse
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

-- ----------------------------------------------------------------------------- Proforma → facture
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

-- ----------------------------------------------------------------------------- Droits
revoke all on function app.advance_method(text), app.advance_shop(text, text), app.clear_quote_advances(text, text),
  app.post_quote_advances(public.quotes), app.delivered_quantities(text) from public, anon, authenticated;
revoke all on function public.convert_quote_to_invoice(text, text, text), public.create_delivery(jsonb), public.delete_delivery(text) from public, anon;
grant execute on function public.convert_quote_to_invoice(text, text, text), public.create_delivery(jsonb), public.delete_delivery(text) to authenticated;

-- ----------------------------------------------------------------------------- Reprise
-- Avances déjà saisies sur les proformas non facturées : caisse et écritures, à leur date
do $$
declare q public.quotes;
begin
  for q in
    select * from public.quotes x
    where x.invoice_id is null and jsonb_array_length(coalesce(x.advances, '[]'::jsonb)) > 0
      and not exists (select 1 from public.journal_entries j where j.reference = x.number and j.label = 'Avance proforma ' || x.number)
  loop
    perform app.post_quote_advances(q);
  end loop;
end $$;

commit;

-- Contrôle : avances des proformas non facturées et ce qui est enregistré
-- (écart attendu à 0 ; la caisse ne reprend que les avances en espèces)
select q.number as proforma,
       (select coalesce(sum((a ->> 'amount')::numeric), 0) from jsonb_array_elements(q.advances) a) as avances,
       (select coalesce(sum((l ->> 'credit')::numeric), 0) from public.journal_entries j, jsonb_array_elements(j.lines) l
         where j.label = 'Avance proforma ' || q.number and l ->> 'account' = '4191') as au_4191,
       (select coalesce(sum(c.amount), 0) from public.cash_movements c where c.quote_id = q.id and c.kind = 'avance') as en_caisse
from public.quotes q
where q.invoice_id is null and jsonb_array_length(coalesce(q.advances, '[]'::jsonb)) > 0
order by q.date desc;
