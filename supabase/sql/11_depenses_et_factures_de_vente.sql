-- =============================================================================
-- Le Peintre Pardier ERP — 11 · Catégories de dépense Chantier et Parking ;
-- une vente et sa facture ne sortent le stock qu'une seule fois
-- Mise à jour autonome (déjà incluse dans 02_functions.sql) : à exécuter seule
-- dans l'éditeur SQL de Supabase, après 10. Ré-exécutable sans risque.
-- =============================================================================
begin;

-- ---------------------------------------------------------------- 1. Catégories de dépense
-- Parking → 612 Transports ; Chantier → 605 Autres achats
create or replace function app.expense_account(p_category text) returns text
language sql immutable set search_path = '' as $$
  select case p_category
    when 'loyer' then '622' when 'transport' then '612' when 'parking' then '612' when 'chantier' then '605' when 'fournitures' then '605'
    when 'marketing' then '627' when 'maintenance' then '624' when 'energie' then '6051'
    when 'telecom' then '628' when 'impots' then '641' when 'achats' then '601' else '658' end
$$;

-- ---------------------------------------------------------------- 2. Facture d'une vente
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

revoke all on function app.expense_account(text), app.guard_invoice_sale(), app.link_invoice_sale() from public, anon, authenticated;

commit;

-- ---------------------------------------------------------------- 3. Contrôle des données existantes
-- Chaque ligne listée est une anomalie à examiner (aucune ligne = tout est en ordre).
select 'Facture de vente ayant sorti du stock' as anomalie, i.number as document, count(*)::text as detail
from public.invoices i
join public.stock_movements m on m.reference = i.number
  and m.reason in ('Vente sur facture', 'Modification de facture', 'Annulation de facture', 'Suppression de facture')
where i.sale_id is not null
group by i.number
union all
select 'Vente facturée plusieurs fois', s.number, string_agg(i.number, ', ')
from public.sales s join public.invoices i on i.sale_id = s.id and i.status <> 'annulee'
group by s.number having count(*) > 1
union all
-- Sorties nettes de la vente (ventes, modifications, annulation) supérieures aux quantités vendues
select 'Vente sortie du stock plusieurs fois', s.number, x.net::text || ' unités sorties pour ' || x.attendu::text || ' vendues'
from public.sales s
cross join lateral (
  select coalesce(sum(case when m.type = 'sortie' then m.quantity when m.type = 'entree' then -m.quantity else 0 end), 0) as net,
         case when s.status in ('brouillon', 'annulee') then 0
              else (select coalesce(sum((i ->> 'quantity')::numeric), 0) from jsonb_array_elements(s.items) i where coalesce(i ->> 'productId', '') <> '') end as attendu
  from public.stock_movements m
  where m.reference = s.number and m.reason in ('Vente comptoir', 'Modification de vente', 'Annulation de vente')
) x
where x.net > x.attendu;
