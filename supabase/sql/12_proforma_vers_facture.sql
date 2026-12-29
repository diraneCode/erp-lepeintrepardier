-- =============================================================================
-- Le Peintre Pardier ERP — 12 · Proforma → facture : boutique choisie, avances reprises
-- Mise à jour autonome (déjà incluse dans 02_functions.sql) : à exécuter seule
-- dans l'éditeur SQL de Supabase, après 11. Ré-exécutable sans risque.
-- Les factures déjà converties ne sont pas modifiées : leurs avances s'enregistrent
-- comme encaissements depuis la Facturation.
-- =============================================================================
begin;

-- Proforma → facture. La facture reprend toutes les lignes (remises comprises) et sort
-- ses produits du stock de la boutique choisie. Chaque avance de la proforma devient un
-- règlement de la facture (à sa date, avec son mode de paiement : caisse et écritures suivent).
drop function if exists public.convert_quote_to_invoice(text);
create or replace function public.convert_quote_to_invoice(p_quote_id text, p_boutique text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_quote public.quotes;
  v_client public.clients;
  v_invoice public.invoices;
  v_shop text;
  v_adv jsonb;
  v_method text;
begin
  select * into v_quote from public.quotes where id = p_quote_id for update;
  if not found then raise exception 'Proforma introuvable' using errcode = 'P0002'; end if;
  if not (app.is_admin() or (app.my_employee_id() is not null and v_quote.owner_id = app.my_employee_id())) then
    raise exception 'Accès refusé : cette action n''est pas autorisée pour votre profil' using errcode = '42501';
  end if;
  if v_quote.invoice_id is not null then
    raise exception 'Cette proforma a déjà été facturée' using errcode = 'P0001';
  end if;
  select * into v_client from public.clients where id = v_quote.client_id;
  -- Boutique choisie, sinon celle de l'utilisateur, sinon la première
  select s.id into v_shop from public.shops s where s.id = p_boutique;
  if p_boutique is not null and v_shop is null then
    raise exception 'Boutique introuvable' using errcode = 'P0002';
  end if;
  if v_shop is null then select s.id into v_shop from public.shops s where s.id = app.my_location(); end if;
  if v_shop is null then select s.id into v_shop from public.shops s order by s.code limit 1; end if;
  insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, quote_id)
  values ('', v_quote.client_id, v_shop, current_date,
          current_date + case when v_client.type = 'entreprise' then 30 else 7 end,
          v_quote.items, 'emise', 0, v_quote.id)
  returning * into v_invoice;
  -- Avances déjà versées par le client → règlements de la facture
  for v_adv in select * from jsonb_array_elements(coalesce(v_quote.advances, '[]'::jsonb)) loop
    if coalesce((v_adv ->> 'amount')::numeric, 0) > 0 then
      v_method := coalesce(nullif(v_adv ->> 'method', ''), 'especes');
      if v_method not in ('especes', 'mobile_money', 'carte', 'virement', 'cheque') then v_method := 'especes'; end if;
      insert into public.payments (invoice_id, date, amount, method, reference)
      values (v_invoice.id, coalesce((v_adv ->> 'date')::date, current_date), (v_adv ->> 'amount')::numeric, v_method,
              'Avance proforma ' || v_quote.number || coalesce(' — ' || nullif(trim(v_adv ->> 'label'), ''), ''));
    end if;
  end loop;
  select * into v_invoice from public.invoices where id = v_invoice.id;
  update public.quotes set status = 'accepte', invoice_id = v_invoice.id where id = v_quote.id;
  perform app.log('Facturation', 'Devis', 'Proforma ' || v_quote.number || ' → ' || v_invoice.number);
  return to_jsonb(v_invoice);
end;
$$;

revoke all on function public.convert_quote_to_invoice(text, text) from public, anon;
grant execute on function public.convert_quote_to_invoice(text, text) to authenticated;

commit;

-- Proformas déjà facturées dont les avances ne figurent pas sur la facture
select q.number as proforma, i.number as facture,
       (select sum((a ->> 'amount')::numeric) from jsonb_array_elements(q.advances) a) as avances,
       i.amount_paid as deja_encaisse
from public.quotes q join public.invoices i on i.id = q.invoice_id
where jsonb_array_length(coalesce(q.advances, '[]'::jsonb)) > 0
  and not exists (select 1 from public.payments p where p.invoice_id = i.id and p.reference like 'Avance proforma %')
order by q.number;
