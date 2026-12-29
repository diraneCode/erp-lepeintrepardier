// Tests des scripts SQL (schéma, fonctions métier, sécurité RLS) dans PGlite.
// Usage : pnpm test:sql
// Les scripts 01 → 06 sont exécutés deux fois (ils doivent être réexécutables),
// puis chaque scénario est joué sous l'identité d'un employé.
import { PGlite } from "@electric-sql/pglite"
import { readFileSync } from "node:fs"

const SQL = new URL("../sql/", import.meta.url)
const SCRIPTS = ["01_schema.sql", "02_functions.sql", "03_policies.sql", "04_storage.sql", "05_indexes.sql"]
const db = new PGlite()
await db.exec(readFileSync(new URL("./supabase-stub.sql", import.meta.url), "utf8"))
for (const pass of [1, 2]) {
  for (const f of SCRIPTS) {
    try {
      await db.exec(readFileSync(new URL(f, SQL), "utf8"))
    } catch (e) {
      console.error(`✘ ${f} (passe ${pass}) : ${e.message}`)
      process.exit(1)
    }
  }
}
console.log("✔ scripts 01 → 05 exécutés deux fois sans erreur")

let ok = 0
let ko = 0
function check(label, cond, detail = "") {
  if (cond) ok++
  else ko++
  console.log(`${cond ? "✔" : "✘"} ${label}${detail ? ` — ${detail}` : ""}`)
}
const q = async (sql, params) => (await db.query(sql, params)).rows
const fails = async (sql, params) => {
  try {
    await db.query(sql, params)
    return null
  } catch (e) {
    return e.message
  }
}

const U = {
  admin: "00000000-0000-0000-0000-000000000001",
  cais: "00000000-0000-0000-0000-000000000002",
  com: "00000000-0000-0000-0000-000000000003",
  com2: "00000000-0000-0000-0000-000000000004",
  mag: "00000000-0000-0000-0000-000000000005",
  susp: "00000000-0000-0000-0000-000000000006",
  gest: "00000000-0000-0000-0000-000000000007",
}
async function as(user, fn) {
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U[user] ?? ""}', false);`)
  try {
    return await fn()
  } finally {
    await db.exec(`reset role; select set_config('request.jwt.claim.sub', '', false);`)
  }
}
const line = (amount, productId = "") => JSON.stringify([{ productId, description: "Article", quantity: 1, unitPrice: amount, discount: 0 }])

// Données de départ (insérées sans utilisateur : les automatismes ne s'appliquent pas)
await db.exec(`
insert into auth.users values ('${U.admin}','admin@p.cm'),('${U.cais}','cais@p.cm'),('${U.com}','com@p.cm'),('${U.com2}','com2@p.cm'),('${U.mag}','mag@p.cm'),('${U.susp}','susp@p.cm'),('${U.gest}','gest@p.cm');
insert into public.warehouses (id, code, name, type, city, address) values ('w1','ENT-1','Entrepôt 1','entrepot','Douala','Bassa'),('w2','ENT-2','Entrepôt 2','entrepot','Yaoundé','Nk');
insert into public.shops (id, code, name, city, address, supply_warehouse_id) values ('s1','BTQ-1','Akwa','Douala','Akwa','w1'),('s2','BTQ-2','Mvan','Yaoundé','Mvan','w2');
insert into public.employees (id, user_id, matricule, first_name, last_name, gender, email, phone, hire_date, department, position, contract_type, base_salary, location_id, role, status) values
 ('e1','${U.admin}','LPP-0001','Ad','Min','H','admin@p.cm','+237600000001','2020-01-01','direction','DG','cdi',1000000,'w1','super_admin','actif'),
 ('e2','${U.cais}','LPP-0002','Cai','Ssiere','F','cais@p.cm','+237600000002','2020-01-01','boutique','Caissière','cdi',200000,'s1','caissiere','actif'),
 ('e3','${U.com}','LPP-0003','Com','Un','H','com@p.cm','+237600000003','2020-01-01','commercial','Commercial(e)','cdi',300000,'w1','commercial','actif'),
 ('e4','${U.com2}','LPP-0004','Com','Deux','F','com2@p.cm','+237600000004','2020-01-01','commercial','Commercial(e)','cdi',300000,'w1','commercial','actif'),
 ('e5','${U.mag}','LPP-0005','Mag','Asinier','H','mag@p.cm','+237600000005','2020-01-01','logistique','Magasinier','cdi',150000,'w2','magasinier','actif'),
 ('e6','${U.susp}','LPP-0006','Sus','Pendu','H','susp@p.cm','+237600000006','2020-01-01','commercial','Commercial(e)','cdi',150000,'w1','commercial','suspendu'),
 ('e7','${U.gest}','LPP-0007','Ges','Tion','F','gest@p.cm','+237600000007','2020-01-01','logistique','Gestionnaire de stock','cdi',250000,'w1','gestionnaire_stock','actif');
insert into public.categories (id, name) values ('c1','Peintures'),('c2','Outillage');
insert into public.products (id, sku, name, category_id, unit, purchase_price, sale_price) values
 ('p1','C1-001','Acrylique 20 L','c1','piece',28000,38500),('p2','C1-002','Glycéro 4 L','c1','piece',12500,17800),('p3','C2-001','Rouleau 180','c2','rouleau',1500,2500);
insert into public.stock_levels (product_id, location_id, quantity) values ('p1','s1',10),('p2','s1',5),('p1','w2',100),('p2','w2',40),('p3','w2',25),('p1','w1',50);
insert into public.clients (id, code, type, name, contact_name, phone, city, segment, owner_id) values
 ('cl1','CLI-0001','entreprise','Client du com','X','+237611','Douala','btp','e3'),
 ('cl2','CLI-0002','entreprise','Client du com2','Y','+237612','Douala','btp','e4'),
 ('cl3','CLI-0003','particulier','Client libre','Z','+237613','Douala','particulier','e4');
insert into public.quotes (id, number, client_id, date, valid_until, items, status, owner_id) values ('d1','01/2026/10','cl1','2026-10-01','2026-10-31','${line(10000)}','envoye','e3');
`)

check("anon : aucun accès aux clients", !!(await fails(`set role anon; select * from public.clients; reset role;`).finally(() => db.exec("reset role"))))

// ------------------------------------------------------------------ Gestion commerciale ouverte à tous
for (const [user, me] of [["mag", "e5"], ["gest", "e7"], ["cais", "e2"]]) {
  await as(user, async () => {
    const cl = await q(`select id from public.clients`)
    check(`${user} : voit tous les clients`, cl.length >= 3, String(cl.length))
    await q(`insert into public.prospects (code, type, name, contact_name, phone, city, segment, source, need, owner_id) values ('', 'particulier', 'Prospect ${user}', 'P', '+2376', 'Douala', 'particulier', 'terrain', 'Peinture', $1)`, [me])
    await q(`insert into public.opportunities (title, client_id, amount, stage, probability, expected_close, owner_id, source) values ('Affaire ${user}', 'cl3', 500000, 'prospection', 10, '2026-12-01', $1, 'terrain')`, [me])
    const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl3', '2026-10-05', '2026-11-04', $2::jsonb, 'brouillon', $1) returning id, number`, [me, line(25000)])
    check(`${user} : crée prospect, opportunité et proforma`, /^\d{2}\/2026\/10$/.test(d.number), d.number)
    await q(`insert into public.followups (target_type, target_id, subject, channel, due_date, owner_id) values ('devis', $2, 'Relance', 'appel', '2026-10-20', $1)`, [me, d.id])
    check(`${user} : programme une relance`, (await q(`select 1 from public.followups where owner_id = $1`, [me])).length === 1)
    check(`${user} : proforma au nom d'un autre refusée`, !!(await fails(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl3', '2026-10-05', '2026-11-04', '[]', 'brouillon', 'e3')`)))
    const [{ i }] = await q(`select public.convert_quote_to_invoice($1) as i`, [d.id])
    check(`${user} : transforme sa proforma en facture et la voit`, (await q(`select 1 from public.invoices where id = $1`, [i.id])).length === 1)
    if (user !== "cais") {
      const [{ s }] = await q(`select public.create_sale($1::jsonb, false) as s`, [JSON.stringify({ boutique_id: "s2", seller_id: me, date: "2026-10-12", payment_method: "mobile_money", status: "livree", channel: "boutique", items: JSON.parse(line(15000)) })])
      check(`${user} : enregistre une vente à son nom`, /^VTE-/.test(s.number), s.number)
      check(`${user} : vente au nom d'un autre refusée`, !!(await fails(`select public.create_sale($1::jsonb, false)`, [JSON.stringify({ boutique_id: "s2", seller_id: "e3", date: "2026-10-12", payment_method: "especes", status: "livree", channel: "boutique", items: JSON.parse(line(1000)) })])))
      check(`${user} : ne voit que ses ventes`, (await q(`select seller_id from public.sales`)).every((r) => r.seller_id === me))
      check(`${user} : ne modifie pas le client d'un autre`, (await q(`update public.clients set name = 'X' where id = 'cl1' returning id`)).length === 0)
    }
  })
}
await as("com", async () => {
  check("commercial : ne voit que ses prospects", (await q(`select owner_id from public.prospects`)).every((r) => r.owner_id === "e3"))
  check("commercial : ne voit pas les proformas des autres", (await q(`select owner_id from public.quotes`)).every((r) => r.owner_id === "e3"))
})
await as("mag", async () => {
  check("magasinier : voit les niveaux de stock des boutiques (vente)", (await q(`select 1 from public.stock_levels where location_id = 's1'`)).length > 0)
  check("magasinier : ne voit pas les mouvements des autres sites", (await q(`select 1 from public.stock_movements where from_location_id = 's1' or to_location_id = 's1'`)).length === 0)
})

// ------------------------------------------------------------------ Ventes, factures, stock
await as("cais", async () => {
  const [{ s }] = await q(`select public.create_sale($1::jsonb, true) as s`, [JSON.stringify({ boutique_id: "s1", seller_id: "e2", client_id: "cl1", date: "2026-10-14", payment_method: "especes", status: "livree", channel: "boutique", items: [{ productId: "p1", description: "Acrylique", quantity: 2, unitPrice: 38500, discount: 0 }] })])
  const [lvl] = await q(`select quantity from public.stock_levels where product_id = 'p1' and location_id = 's1'`)
  check("vente : stock décrémenté", lvl.quantity === 8, String(lvl.quantity))
  const [inv] = await q(`select status, amount_paid::int paid from public.invoices where sale_id = $1`, [s.id])
  check("vente : facture créée et soldée", inv.status === "payee" && inv.paid === 77000, JSON.stringify(inv))
  check("vente : stock insuffisant refusé", (await fails(`select public.create_sale($1::jsonb, false)`, [JSON.stringify({ boutique_id: "s1", seller_id: "e2", date: "2026-10-14", payment_method: "especes", status: "livree", channel: "boutique", items: [{ productId: "p2", description: "G", quantity: 99, unitPrice: 1, discount: 0 }] })]))?.includes("Stock insuffisant"))
  check("caissière : vente hors de sa boutique refusée", !!(await fails(`select public.create_sale($1::jsonb, false)`, [JSON.stringify({ boutique_id: "s2", seller_id: "e2", date: "2026-10-14", payment_method: "especes", status: "livree", channel: "boutique", items: JSON.parse(line(100)) })])))
})

// ------------------------------------------------------------------ Mouvements de stock : référence facultative, motif libre
await as("gest", async () => {
  await q(`insert into public.stock_movements (product_id, type, quantity, to_location_id, reason) values ('p3', 'entree', 5, 'w1', 'Livraison fournisseur Batimat')`)
  const [m] = await q(`select reference, reason, user_id from public.stock_movements where reason = 'Livraison fournisseur Batimat'`)
  check("stock : mouvement sans référence, motif libre", m.reference === null && m.user_id === "e7", JSON.stringify(m))
  check("stock : motif obligatoire", !!(await fails(`insert into public.stock_movements (product_id, type, quantity, to_location_id, reason) values ('p3', 'entree', 1, 'w1', '  ')`)))
})

// ------------------------------------------------------------------ Fiche produit : stock et seuil par site
await as("gest", async () => {
  const [{ n }] = await q(`select public.set_product_stock('p3', $1::jsonb) as n`, [JSON.stringify([{ locationId: "s1", quantity: 12, minStock: 4 }, { locationId: "w1", quantity: 5, minStock: null }])])
  const lv = Object.fromEntries((await q(`select location_id, quantity, min_stock from public.stock_levels where product_id = 'p3'`)).map((r) => [r.location_id, r]))
  check("fiche produit : stock fixé par site (sans doublon)", lv.s1.quantity === 12 && lv.w1.quantity === 5 && lv.w2.quantity === 25, JSON.stringify(lv))
  check("fiche produit : seuil propre au site, vide = seuil du produit", lv.s1.min_stock === 4 && lv.w1.min_stock === null, JSON.stringify(lv))
  const adj = await q(`select to_location_id location_id, quantity from public.stock_movements where product_id = 'p3' and reason = 'Mise à jour depuis la fiche produit'`)
  check("fiche produit : seuls les écarts sont tracés", n === 1 && adj.length === 1 && adj[0].location_id === "s1" && adj[0].quantity === 12, JSON.stringify(adj))
})
await as("mag", async () => {
  check("fiche produit : magasinier limité à son site", !!(await fails(`select public.set_product_stock('p3', $1::jsonb)`, [JSON.stringify([{ locationId: "s1", quantity: 1 }])])))
})
await as("com", async () => {
  check("fiche produit : commercial non autorisé", !!(await fails(`select public.set_product_stock('p3', $1::jsonb)`, [JSON.stringify([{ locationId: "w1", quantity: 1 }])])))
})

// ------------------------------------------------------------------ Inventaire
await as("mag", async () => {
  const [{ id }] = await q(`select public.create_inventory($1::jsonb) as id`, [JSON.stringify({ locationId: "w2", label: "Inventaire mensuel", scope: "stock" })])
  const lines = await q(`select product_id, expected from public.inventory_lines where inventory_id = $1 order by product_id`, [id])
  check("inventaire : fiche créée avec le stock théorique du site", lines.length === 3 && lines.find((l) => l.product_id === "p1").expected === 100, JSON.stringify(lines))
  const [inv] = await q(`select number, status from public.inventories where id = $1`, [id])
  check("inventaire : numéro attribué, en cours", /^INV-\d{4}-\d{4}$/.test(inv.number) && inv.status === "en_cours", JSON.stringify(inv))
  check("inventaire : autre site refusé (magasinier)", !!(await fails(`select public.create_inventory($1::jsonb)`, [JSON.stringify({ locationId: "s1", label: "X", scope: "stock" })])))
  await q(`select public.save_inventory_counts($1, $2::jsonb)`, [id, JSON.stringify([{ productId: "p1", counted: 97, comment: "3 seaux abîmés" }, { productId: "p2", counted: 40 }, { productId: "p3", counted: 26 }])])
  const counted = await q(`select product_id, counted from public.inventory_lines where inventory_id = $1 and counted is not null`, [id])
  check("inventaire : comptage enregistré", counted.length === 3)
  // Une vente pendant l'inventaire : l'ajustement porte sur l'écart avec le stock réel au moment de la validation
  await db.exec("reset role")
  await db.exec(`update public.stock_levels set quantity = 99 where product_id = 'p1' and location_id = 'w2'`)
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.mag}', false);`)
  const [{ n }] = await q(`select public.validate_inventory($1) as n`, [id])
  check("inventaire : validation → ajustements des écarts", n === 2, String(n))
  const lv = Object.fromEntries((await q(`select product_id, quantity from public.stock_levels where location_id = 'w2'`)).map((r) => [r.product_id, r.quantity]))
  check("inventaire : stock aligné sur le comptage", lv.p1 === 97 && lv.p2 === 40 && lv.p3 === 26, JSON.stringify(lv))
  const adj = await q(`select type, quantity, reason, reference from public.stock_movements where reference = $1 order by product_id`, [inv.number])
  check("inventaire : mouvements d'ajustement tracés", adj.length === 2 && adj.every((a) => a.type === "ajustement") && adj[0].quantity === -2, JSON.stringify(adj))
  check("inventaire : validé, plus modifiable", !!(await fails(`select public.save_inventory_counts($1, '[{"productId":"p1","counted":1}]'::jsonb)`, [id])))
  check("inventaire : double validation refusée", !!(await fails(`select public.validate_inventory($1)`, [id])))
})
await as("com", async () => {
  check("commercial : pas de création d'inventaire", !!(await fails(`select public.create_inventory($1::jsonb)`, [JSON.stringify({ locationId: "w1", label: "X", scope: "all" })])))
})
await as("gest", async () => {
  const [{ id }] = await q(`select public.create_inventory($1::jsonb) as id`, [JSON.stringify({ locationId: "w1", label: "Tournant outillage", scope: "category", categoryId: "c2" })])
  const lines = await q(`select product_id, expected from public.inventory_lines where inventory_id = $1`, [id])
  check("inventaire : par catégorie, produits sans stock inclus (théorique 0 ou réel)", lines.length === 1 && lines[0].product_id === "p3", JSON.stringify(lines))
  await q(`select public.cancel_inventory($1)`, [id])
  check("inventaire : annulation", (await q(`select status from public.inventories where id = $1`, [id]))[0].status === "annule")
})

// ------------------------------------------------------------------ Caisse
await as("cais", async () => {
  const bal = async () => Number((await q(`select coalesce(sum(case when direction='entree' then amount else -amount end),0) b from public.cash_movements where location_id='s1'`))[0].b)
  const b0 = await bal()
  check("caisse : vente avec facture en espèces → entrée en caisse", b0 === 77000, String(b0))
  check("caisse : versement supérieur au solde refusé", (await fails(`insert into public.cash_movements (number, location_id, direction, kind, amount, label, bank_name, deposit_mode) values ('', 's1', 'sortie', 'versement_banque', $1, 'V', 'BICEC', 'especes')`, [b0 + 1]))?.includes("insuffisant"))
  await q(`insert into public.cash_movements (number, location_id, direction, kind, amount, label, bank_name, deposit_mode, slip_number, depositor) values ('', 's1', 'entree', 'versement_banque', 50000, 'Versement', 'Afriland First Bank', 'especes', 'BV-1', 'Cai')`)
  check("caisse : versement en banque (sens imposé, solde mis à jour)", (await bal()) === 27000)
  const [{ n }] = await q(`select public.cash_expense($1::jsonb) as n`, [JSON.stringify({ locationId: "s1", amount: 5000, category: "transport", description: "Taxi", supplier: "Taxi" })])
  check("caisse : dépense de caisse payée", (await q(`select status from public.expenses where number = $1`, [n]))[0].status === "payee" && (await bal()) === 22000)
  check("caisse : brouillard non modifiable", (await q(`update public.cash_movements set amount = 1 returning id`)).length === 0 && (await q(`delete from public.cash_movements returning id`)).length === 0)
})
await as("mag", async () => {
  check("caisse : invisible pour le magasinier", (await q(`select id from public.cash_movements`)).length === 0)
})

// ------------------------------------------------------------------ Paie, pointage, compte suspendu
await as("admin", async () => {
  await q(`insert into public.attendance (employee_id, date, check_in, check_out, break_minutes, status, overtime_minutes) values ('e3', '2026-12-01', '08:00', '20:00', 60, 'present', 180)`)
  await q(`select public.generate_payslips('2026-12')`)
  const [{ ot }] = await q(`select overtime::int ot from public.payslips where employee_id = 'e3' and period = '2026-12'`)
  check("paie : heures sup. reprises (3 h → 6 200 FCFA)", ot === 6200, String(ot))
  const cols = (await q(`select column_name from information_schema.columns where table_schema = 'public' and table_name = 'products'`)).map((r) => r.column_name)
  check("TVA : colonne retirée des produits", !cols.includes("tax_rate"))
  const [inv] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status) values ('', 'cl1', 's1', '2026-10-20', '2026-10-20', '[{"productId":"","description":"Service","quantity":2,"unitPrice":10000,"discount":10,"taxRate":19.25}]', 'emise') returning number`)
  const [je] = await q(`select lines from public.journal_entries where reference = $1`, [inv.number])
  check("TVA : facture comptabilisée sans TVA (411 / 701, total après remise)", je.lines.length === 2 && je.lines[0].debit === 18000 && !je.lines.some((l) => l.account === "4431"), JSON.stringify(je.lines))
})
// ------------------------------------------------------------------ Caisse : modification et suppression des pièces et des dépenses
await as("cais", async () => {
  const cash = async () => Number((await q(`select coalesce(sum(case when direction='entree' then amount else -amount end),0) b from public.cash_movements where location_id='s1'`))[0].b)
  const asAdmin = async (fn) => { await db.exec("reset role"); try { return await fn() } finally { await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.cais}', false);`) } }
  const c0 = await cash()

  // Pièce saisie en caisse : approvisionnement modifié puis supprimé
  const [m] = await q(`insert into public.cash_movements (number, location_id, direction, kind, amount, label) values ('', 's1', 'entree', 'apport', 50000, 'Fonds de caisse') returning id, number`)
  await q(`select public.update_cash_movement($1, $2::jsonb)`, [m.id, JSON.stringify({ amount: 80000, label: "Fonds de caisse corrigé" })])
  check("caisse : pièce modifiée, solde ajusté", (await cash()) === c0 + 80000, String((await cash()) - c0))
  const je = await asAdmin(() => q(`select lines from public.journal_entries where reference = $1`, [m.number]))
  check("caisse : écriture de la pièce recalculée (une seule)", je.length === 1 && je[0].lines[0].debit === 80000, JSON.stringify(je))
  check("caisse : sortie modifiée au-delà du solde refusée", (await fails(`select public.update_cash_movement($1, $2::jsonb)`, [m.id, JSON.stringify({ kind: "autre_sortie", amount: 999999999 })]))?.includes("Solde de caisse insuffisant"))
  await q(`select public.delete_cash_movement($1)`, [m.id])
  check("caisse : pièce supprimée avec son écriture", (await cash()) === c0 && (await asAdmin(() => q(`select 1 from public.journal_entries where reference = $1`, [m.number]))).length === 0)

  // Dépense payée en caisse : modifiée puis supprimée
  const [{ n }] = await q(`select public.cash_expense($1::jsonb) as n`, [JSON.stringify({ locationId: "s1", amount: 10000, category: "transport", description: "Taxi livraison", supplier: "Taxi", hasReceipt: true })])
  const [e] = await q(`select id from public.expenses where number = $1`, [n])
  check("dépense : sortie de caisse initiale", (await cash()) === c0 - 10000, String((await cash()) - c0))
  await q(`select public.update_expense($1, $2::jsonb)`, [e.id, JSON.stringify({ amount: 15000, description: "Taxi livraison (aller-retour)" })])
  const [ex] = await q(`select amount::int amount, status, description from public.expenses where id = $1`, [e.id])
  check("dépense payée modifiée par la caissière", ex.amount === 15000 && ex.status === "payee" && ex.description === "Taxi livraison (aller-retour)", JSON.stringify(ex))
  check("dépense modifiée : caisse ajustée", (await cash()) === c0 - 15000, String((await cash()) - c0))
  const dj = await asAdmin(() => q(`select lines from public.journal_entries where reference = $1`, [n]))
  check("dépense modifiée : une seule écriture au nouveau montant", dj.length === 1 && dj[0].lines[0].debit === 15000, JSON.stringify(dj))
  const [cm] = await q(`select id from public.cash_movements where expense_id = $1`, [e.id])
  check("caisse : pièce de dépense non modifiable directement", (await fails(`select public.update_cash_movement($1, '{"amount": 1}'::jsonb)`, [cm.id]))?.includes("Modifiez la dépense"))
  await q(`select public.delete_cash_movement($1)`, [cm.id])
  check("dépense supprimée depuis la caisse : dépense, sortie et écriture retirées",
    (await cash()) === c0 && (await q(`select 1 from public.expenses where id = $1`, [e.id])).length === 0 &&
    (await asAdmin(() => q(`select 1 from public.journal_entries where reference = $1`, [n]))).length === 0)

  const [sale] = await q(`select id from public.cash_movements where kind in ('vente', 'encaissement') and location_id = 's1' limit 1`)
  check("caisse : pièce d'une vente non modifiable", !!(await fails(`select public.update_cash_movement($1, '{"amount": 1}'::jsonb)`, [sale.id])))
  check("caisse : pièce d'une vente non supprimable", !!(await fails(`select public.delete_cash_movement($1)`, [sale.id])))
})
await as("com", async () => {
  await db.exec("reset role")
  const [m] = await q(`select id from public.cash_movements where kind = 'apport' limit 1`)
  const [e] = await q(`select id from public.expenses limit 1`)
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.com}', false);`)
  check("caisse : commercial ne modifie ni ne supprime une pièce", !m || (!!(await fails(`select public.update_cash_movement($1, '{"amount": 1}'::jsonb)`, [m.id])) && !!(await fails(`select public.delete_cash_movement($1)`, [m.id]))))
  check("dépense : commercial ne modifie pas une dépense d'un site", !e || !!(await fails(`select public.update_expense($1, '{"amount": 1}'::jsonb)`, [e.id])))
})

// ------------------------------------------------------------------ Modification d'une vente
await as("cais", async () => {
  const stock = async (pid) => (await q(`select quantity from public.stock_levels where product_id = $1 and location_id = 's1'`, [pid]))[0].quantity
  const cash = async () => Number((await q(`select coalesce(sum(case when direction='entree' then amount else -amount end),0) b from public.cash_movements where location_id='s1'`))[0].b)
  const it = (pid, qty, price) => [{ productId: pid, description: "Article", quantity: qty, unitPrice: price, discount: 0 }]
  const base = { boutique_id: "s1", seller_id: "e2", date: "2026-10-25", payment_method: "especes", status: "livree", channel: "boutique" }
  const upd = (id, patch) => q(`select public.update_sale($1, $2::jsonb)`, [id, JSON.stringify(patch)])

  // Vente comptoir en espèces
  const s0 = await stock("p1"), c0 = await cash()
  const [{ s }] = await q(`select public.create_sale($1::jsonb, false) as s`, [JSON.stringify({ ...base, items: it("p1", 1, 38500) })])
  await upd(s.id, { items: it("p1", 3, 38500), notes: "Client revenu chercher 2 seaux" })
  check("vente modifiée : seul l'écart sort du stock", (await stock("p1")) === s0 - 3, String((await stock("p1")) - s0))
  check("vente modifiée : complément d'espèces en caisse", (await cash()) === c0 + 3 * 38500, String((await cash()) - c0))
  await db.exec("reset role")
  const je = await q(`select lines from public.journal_entries where label = $1`, [`Vente ${s.number}`])
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.cais}', false);`)
  check("vente modifiée : une seule écriture, au nouveau total", je.length === 1 && je[0].lines[0].debit === 115500, JSON.stringify(je))
  const [m] = await q(`select number, notes from public.sales where id = $1`, [s.id])
  check("vente modifiée : même numéro, notes enregistrées", m.number === s.number && m.notes === "Client revenu chercher 2 seaux", JSON.stringify(m))
  await upd(s.id, { paymentMethod: "mobile_money" })
  check("vente passée en mobile money : espèces rendues par la caisse", (await cash()) === c0, String((await cash()) - c0))
  check("vente : stock insuffisant refusé à la modification", (await fails(`select public.update_sale($1, $2::jsonb)`, [s.id, JSON.stringify({ items: it("p1", 999, 1) })]))?.includes("Stock insuffisant"))
  check("vente : crédit sans client refusé", !!(await fails(`select public.update_sale($1, $2::jsonb)`, [s.id, JSON.stringify({ paymentMethod: "credit" })])))
  check("vente : autre boutique refusée (caissière)", !!(await fails(`select public.update_sale($1, $2::jsonb)`, [s.id, JSON.stringify({ boutiqueId: "s2" })])))

  // Vente facturée et payée en espèces
  const c1 = await cash()
  const [{ s: f }] = await q(`select public.create_sale($1::jsonb, true) as s`, [JSON.stringify({ ...base, client_id: "cl1", items: it("p2", 1, 17800) })])
  await upd(f.id, { items: it("p2", 2, 17800) })
  const [inv] = await q(`select number, status, amount_paid::int paid, items from public.invoices where sale_id = $1`, [f.id])
  check("vente facturée modifiée : facture alignée et soldée", inv.status === "payee" && inv.paid === 35600 && inv.items[0].quantity === 2, JSON.stringify(inv))
  check("vente facturée modifiée : caisse au nouveau montant", (await cash()) === c1 + 35600, String((await cash()) - c1))
  await db.exec("reset role")
  const ve = await q(`select 1 from public.journal_entries where journal = 'VE' and reference = $1`, [inv.number])
  const reg = await q(`select 1 from public.journal_entries where label = $1`, [`Règlement ${inv.number}`])
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.cais}', false);`)
  check("vente facturée modifiée : une écriture de vente et un règlement", ve.length === 1 && reg.length === 1, `${ve.length}/${reg.length}`)
  check("vente facturée : client obligatoire", !!(await fails(`select public.update_sale($1, $2::jsonb)`, [f.id, JSON.stringify({ clientId: "" })])))
  await q(`select public.cancel_sale($1)`, [s.id])
  check("vente annulée : plus modifiable", !!(await fails(`select public.update_sale($1, '{}'::jsonb)`, [s.id])))
})
await as("com", async () => {
  const [{ v }] = await q(`select public.create_sale($1::jsonb, false) as v`, [JSON.stringify({ boutique_id: "s2", seller_id: "e3", date: "2026-10-26", payment_method: "mobile_money", status: "livree", channel: "boutique", items: JSON.parse(line(1000)) })])
  check("vente : commercial ne peut pas modifier (même la sienne)", !!(await fails(`select public.update_sale($1, '{"notes":"x"}'::jsonb)`, [v.id])))
})

// ------------------------------------------------------------------ Factures et proformas : modification, suppression
await as("cais", async () => {
  const items = (n) => JSON.stringify([{ productId: "", description: "Prestation", quantity: 1, unitPrice: n, discount: 0 }])
  const [inv] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status) values ('', 'cl1', 's1', '2026-10-21', '2026-11-21', $1::jsonb, 'emise') returning id, number`, [items(100000)])
  await q(`insert into public.payments (invoice_id, date, amount, method, reference) values ($1, '2026-10-22', 30000, 'especes', 'REG-1')`, [inv.id])
  const edit = (n, extra = {}) => q(`select public.update_invoice($1, $2::jsonb)`, [inv.id, JSON.stringify({ clientId: "cl1", boutiqueId: "s1", date: "2026-10-21", dueDate: "2026-11-30", items: JSON.parse(items(n)), notes: "", status: "emise", ...extra })])
  check("facture : total inférieur à l'encaissé refusé", (await fails(`select public.update_invoice($1, $2::jsonb)`, [inv.id, JSON.stringify({ items: JSON.parse(items(20000)) })]))?.includes("inférieur au montant déjà encaissé"))
  await edit(50000)
  const [after] = await q(`select status, due_date::text due, amount_paid::int paid from public.invoices where id = $1`, [inv.id])
  check("facture émise modifiée : statut suit l'encaissement", after.status === "partielle" && after.due === "2026-11-30" && after.paid === 30000, JSON.stringify(after))
  const ve = await q(`select lines from public.journal_entries where journal = 'VE' and reference = $1`, [inv.number])
  check("facture modifiée : écriture de vente recalculée (une seule)", ve.length === 1 && ve[0].lines[0].debit === 50000, JSON.stringify(ve))
  check("facture : déplacement vers une autre boutique refusé (caissière)", !!(await fails(`select public.update_invoice($1, $2::jsonb)`, [inv.id, JSON.stringify({ boutiqueId: "s2", items: JSON.parse(items(50000)) })])))
  const [saleInv] = await q(`select id from public.invoices where sale_id is not null limit 1`)
  check("facture issue d'une vente : suppression refusée", (await fails(`select public.delete_invoice($1)`, [saleInv.id]))?.includes("annulez la vente"))

  const bal = async () => Number((await q(`select coalesce(sum(case when direction='entree' then amount else -amount end),0) b from public.cash_movements where location_id='s1'`))[0].b)
  const b0 = await bal()
  await q(`select public.delete_invoice($1)`, [inv.id])
  check("facture supprimée : règlements et écritures supprimés",
    (await q(`select 1 from public.invoices where id = $1`, [inv.id])).length === 0 &&
    (await q(`select 1 from public.payments where invoice_id = $1`, [inv.id])).length === 0)
  await db.exec("reset role")
  const je = await q(`select 1 from public.journal_entries where reference = $1 or label = $2`, [inv.number, `Règlement ${inv.number}`])
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.cais}', false);`)
  check("facture supprimée : plus aucune écriture", je.length === 0, String(je.length))
  check("facture supprimée : espèces sorties de la caisse (annulation)", (await bal()) === b0 - 30000, String((await bal()) - b0))
})
// ------------------------------------------------------------------ Factures hors vente : stock de la boutique
await db.exec(`insert into public.invoices (id, number, client_id, boutique_id, date, due_date, items, status) values ('legacy', 'FAC-ANCIENNE', 'cl1', 's1', '2026-01-02', '2026-01-09', '[{"productId":"p2","description":"G","quantity":1,"unitPrice":17800,"discount":0}]', 'emise')`)
await as("cais", async () => {
  const lvl = async () => (await q(`select quantity from public.stock_levels where product_id = 'p2' and location_id = 's1'`))[0].quantity
  const items = (n) => JSON.stringify([{ productId: "p2", description: "Glycéro", quantity: n, unitPrice: 17800, discount: 0 }])
  const start = await lvl()
  const [a] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status) values ('', 'cl1', 's1', '2026-10-21', '2026-11-21', $1::jsonb, 'emise') returning id, number, stock_moved`, [items(2)])
  check("facture émise hors vente : stock décrémenté", (await lvl()) === start - 2 && a.stock_moved, String(await lvl()))
  const mv = await q(`select type, quantity from public.stock_movements where reference = $1`, [a.number])
  check("facture émise : mouvement de sortie tracé", mv.length === 1 && mv[0].type === "sortie" && mv[0].quantity === 2, JSON.stringify(mv))
  check("facture : stock insuffisant refusé", (await fails(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status) values ('', 'cl1', 's1', '2026-10-21', '2026-11-21', $1::jsonb, 'emise')`, [items(999)]))?.includes("Stock insuffisant"))
  const [b] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status) values ('', 'cl1', 's1', '2026-10-21', '2026-11-21', $1::jsonb, 'brouillon') returning id`, [items(1)])
  check("facture brouillon : stock inchangé", (await lvl()) === start - 2)
  const edit = (id, n, status = "emise") => q(`select public.update_invoice($1, $2::jsonb)`, [id, JSON.stringify({ clientId: "cl1", boutiqueId: "s1", date: "2026-10-21", dueDate: "2026-11-21", items: JSON.parse(items(n)), notes: "", status })])
  await edit(b.id, 1)
  check("brouillon émis : stock décrémenté", (await lvl()) === start - 3, String(await lvl()))
  await edit(a.id, 1)
  check("facture modifiée (2 → 1) : l'écart revient en stock", (await lvl()) === start - 2, String(await lvl()))
  check("facture modifiée au-delà du stock : refusée", (await fails(`select public.update_invoice($1, $2::jsonb)`, [a.id, JSON.stringify({ items: JSON.parse(items(999)) })]))?.includes("Stock insuffisant"))
  await q(`update public.invoices set status = 'annulee' where id = $1`, [a.id])
  check("facture annulée : stock réintégré", (await lvl()) === start - 1, String(await lvl()))
  await q(`select public.delete_invoice($1)`, [b.id])
  check("facture supprimée : stock réintégré", (await lvl()) === start, String(await lvl()))
  await q(`update public.invoices set status = 'annulee' where id = 'legacy'`)
  check("facture antérieure au contrôle annulée : stock inchangé", (await lvl()) === start, String(await lvl()))
  const [{ s }] = await q(`select public.create_sale($1::jsonb, true) as s`, [JSON.stringify({ boutique_id: "s1", seller_id: "e2", client_id: "cl1", date: "2026-10-21", payment_method: "especes", status: "livree", channel: "boutique", items: JSON.parse(items(1)) })])
  check("vente facturée : stock sorti une seule fois", (await lvl()) === start - 1, String(await lvl()))
  await q(`select public.cancel_sale($1)`, [s.id])
  check("vente facturée annulée : stock réintégré une seule fois", (await lvl()) === start, String(await lvl()))
})
await as("admin", async () => {
  const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl1', '2026-10-05', '2026-11-04', $1::jsonb, 'accepte', 'e1') returning id`, [JSON.stringify([{ productId: "p2", description: "Glycéro", quantity: 1, unitPrice: 17800, discount: 0 }])])
  const [before] = await q(`select quantity from public.stock_levels where product_id = 'p2' and location_id = 's1'`)
  await q(`select public.convert_quote_to_invoice($1)`, [d.id])
  const [after] = await q(`select quantity from public.stock_levels where product_id = 'p2' and location_id = 's1'`)
  check("proforma convertie en facture : stock décrémenté", after.quantity === before.quantity - 1, `${before.quantity} → ${after.quantity}`)
  const [big] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl1', '2026-10-05', '2026-11-04', $1::jsonb, 'accepte', 'e1') returning id`, [JSON.stringify([{ productId: "p2", description: "Glycéro", quantity: 999, unitPrice: 17800, discount: 0 }])])
  check("proforma convertie : stock insuffisant refusé", (await fails(`select public.convert_quote_to_invoice($1)`, [big.id]))?.includes("Stock insuffisant"))
})
await as("com", async () => {
  const [inv] = await q(`select id from public.invoices where sale_id is null limit 1`)
  check("facture : commercial ne peut ni modifier ni supprimer", !!inv && !!(await fails(`select public.delete_invoice($1)`, [inv.id])) && !!(await fails(`select public.update_invoice($1, '{}'::jsonb)`, [inv.id])))
  const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl1', '2026-10-05', '2026-11-04', $1::jsonb, 'brouillon', 'e3') returning id`, [line(5000)])
  await q(`insert into public.followups (target_type, target_id, subject, channel, due_date, owner_id) values ('devis', $1, 'Relance', 'appel', '2026-10-10', 'e3')`, [d.id])
  await q(`delete from public.quotes where id = $1`, [d.id])
  check("proforma : l'auteur la supprime, ses relances avec", (await q(`select 1 from public.quotes where id = $1`, [d.id])).length === 0 && (await q(`select 1 from public.followups where target_id = $1`, [d.id])).length === 0)
})
await as("com2", async () => {
  const before = (await q(`select count(*)::int n from public.quotes where owner_id = 'e3'`))
  await q(`delete from public.quotes where owner_id = 'e3'`)
  await db.exec("reset role")
  const [{ n }] = await q(`select count(*)::int n from public.quotes where owner_id = 'e3'`)
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.com2}', false);`)
  check("proforma : suppression de celle d'un autre sans effet", before[0].n === 0 && n > 0, String(n))
})
// ------------------------------------------------------------------ Proforma avec remise
await as("admin", async () => {
  const items = JSON.stringify([
    { productId: "", custom: true, description: "Traitement", quantity: 2, unitPrice: 50000, discount: 0, section: "traitement" },
    { productId: "", custom: true, description: "Remise fidélité", quantity: 1, unitPrice: -10000, discount: 0, section: "remises", rate: 10, rateBase: "total" },
  ])
  const advances = JSON.stringify([{ label: "Avance à la commande", date: "2026-10-06", amount: 30000 }, { label: "Avance démarrage", date: "2026-10-20", amount: 20000 }])
  const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id, advances) values ('', 'cl1', '2026-10-05', '2026-11-04', $1::jsonb, 'accepte', 'e1', $2::jsonb) returning id, advances`, [items, advances])
  check("proforma : plusieurs avances client enregistrées", d.advances.length === 2 && d.advances[1].amount === 20000, JSON.stringify(d.advances))
  const [{ i }] = await q(`select public.convert_quote_to_invoice($1) as i`, [d.id])
  const [je] = await q(`select lines from public.journal_entries where journal = 'VE' and reference = $1`, [i.number])
  check("proforma remisée → facture au total après remise", je?.lines[0].debit === 90000, JSON.stringify(je))
  check("proforma → facture : ligne de remise reprise", i.items.some((x) => x.section === "remises" && x.unitPrice === -10000), JSON.stringify(i.items))
  const pays = await q(`select date::text, amount::int, method, reference from public.payments where invoice_id = $1 order by date`, [i.id])
  check("proforma → facture : avances reprises en règlements", pays.length === 2 && pays[0].amount === 30000 && pays[0].date === "2026-10-06" && pays[0].method === "especes" && i.amount_paid == 50000 && i.status === "partielle", JSON.stringify({ pays, paid: i.amount_paid, st: i.status }))
  const [qn] = await q(`select number from public.quotes where id = $1`, [d.id])
  const cash = await q(`select amount::int, date::text, location_id from public.cash_movements where kind = 'avance' and quote_id = $1 order by date`, [d.id])
  check("avances : entrées en caisse à leur réception (date de l'avance)", cash.length === 2 && cash[0].date === "2026-10-06" && cash[0].location_id === "s1", JSON.stringify(cash))
  const av = await q(`select journal, lines from public.journal_entries where label = $1`, ["Avance proforma " + qn.number])
  check("avances : écritures trésorerie / 4191", av.length === 2 && av.every((e) => e.journal === "CA" && e.lines[0].account === "571" && e.lines[1].account === "4191"), JSON.stringify(av))
  const again = await q(`select 1 from public.cash_movements where kind = 'encaissement' and reference = $1`, [i.number])
  const od = await q(`select lines from public.journal_entries where journal = 'OD' and label = $1`, ["Règlement " + i.number])
  check("proforma → facture : avances reprises sans seconde entrée en caisse (4191 → 411)", again.length === 0 && od.length === 2 && od[0].lines[0].account === "4191" && od[0].lines[1].account === "411", JSON.stringify({ again, od }))
  check("proforma facturée : avances verrouillées", /déjà reprises/.test((await fails(`update public.quotes set advances = '[]' where id = $1`, [d.id])) ?? ""))
  // Boutique choisie à la conversion (stock et caisse de cette boutique)
  const [d2] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id, advances) values ('', 'cl1', '2026-10-05', '2026-11-04', $1::jsonb, 'accepte', 'e1', $2::jsonb) returning id`, [line(5000), JSON.stringify([{ label: "Acompte", date: "2026-10-07", amount: 2000, method: "mobile_money" }])])
  const [{ i: i2 }] = await q(`select public.convert_quote_to_invoice($1, 's2') as i`, [d2.id])
  const [p2] = await q(`select method from public.payments where invoice_id = $1`, [i2.id])
  check("proforma → facture : boutique choisie et mode de l'avance", i2.boutique_id === "s2" && p2?.method === "mobile_money", JSON.stringify({ b: i2.boutique_id, p2 }))
})
// ------------------------------------------------------------------ Date choisie reprise partout
{
  const D = "2026-03-10"
  const n = {}
  const sale = (id) => JSON.stringify({ id, number: "", date: D, boutique_id: "s1", seller_id: "e1", client_id: null, channel: "boutique", payment_method: "especes", status: "livree", items: JSON.parse(line(38500, "p1")) })
  const dates = async () => ({
    caisse: (await q(`select date::text d from public.cash_movements where reference = $1`, [n.exp])).map((r) => r.d),
    compta: (await q(`select date::text d from public.journal_entries where reference = $1`, [n.exp])).map((r) => r.d),
    vente: (await q(`select date::date::text d from public.stock_movements where reference = $1`, [n.sale])).map((r) => r.d),
    facture: (await q(`select date::date::text d from public.stock_movements where reference = $1 and reason = 'Vente sur facture'`, [n.inv])).map((r) => r.d),
    inventaire: (await q(`select date::date::text d from public.stock_movements where reference = $1`, [n.stk])).map((r) => r.d),
  })
  const allAt = (o) => Object.values(o).every((v) => v.length === 1 && v[0] === D)
  await as("admin", async () => {
    await q(`insert into public.stock_movements (product_id, type, quantity, to_location_id, reason) values ('p1', 'entree', 20, 's1', 'Test dates')`)
    n.sale = (await q(`select public.create_sale($1::jsonb) as s`, [sale("vdate")]))[0].s.number
    n.exp = (await q(`select public.cash_expense($1::jsonb) as n`, [JSON.stringify({ locationId: "s1", date: D, amount: 1000, category: "transport", description: "Course", supplier: "Moto" })]))[0].n
    n.inv = (await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid) values ('', 'cl1', 's1', $1, $1, $2::jsonb, 'emise', 0) returning number`, [D, line(38500, "p1")]))[0].number
    const [{ id }] = await q(`select public.create_inventory($1::jsonb) as id`, [JSON.stringify({ locationId: "s1", date: D, label: "Dates", scope: "selection", productIds: ["p1"] })])
    await q(`select public.save_inventory_counts($1, $2::jsonb)`, [id, JSON.stringify([{ productId: "p1", counted: 3 }])])
    await q(`select public.validate_inventory($1)`, [id])
    n.stk = (await q(`select number from public.inventories where id = $1`, [id]))[0].number
  })
  let got = await dates()
  check("dates : caisse, écritures et stock à la date du document", allAt(got), JSON.stringify(got))

  // Reprise des anciennes lignes par le script 10 (exécuté deux fois)
  await q(`update public.cash_movements set date = '2026-03-17' where reference = $1`, [n.exp])
  await q(`update public.journal_entries set date = '2026-03-17' where reference = $1`, [n.exp])
  await q(`update public.stock_movements set date = '2026-03-17 14:30' where reference in ($1, $2, $3)`, [n.sale, n.inv, n.stk])
  const levels = async () => JSON.stringify(await q(`select product_id, location_id, quantity from public.stock_levels order by 1, 2`))
  const before = await levels()
  const script = readFileSync(new URL("10_dates_documents.sql", SQL), "utf8")
  await db.exec(script)
  await db.exec(script)
  got = await dates()
  check("script 10 : anciennes lignes corrigées", allAt(got), JSON.stringify(got))
  const [h] = await q(`select to_char(date, 'HH24:MI') h from public.stock_movements where reference = $1`, [n.sale])
  check("script 10 : heure de saisie conservée, niveaux de stock inchangés", h.h === "14:30" && (await levels()) === before, h.h)
  const [old] = await q(`select count(*)::int n from app.dates_corrigees where ancienne_date::date = '2026-03-17'`)
  check("script 10 : anciennes dates conservées", old.n === 5, String(old.n))
  await as("admin", async () => {
    await q(`select public.cancel_sale('vdate')`)
    const [c] = await q(`select date::date = (now() at time zone 'Africa/Douala')::date as ok from public.stock_movements where reference = $1 and type = 'entree'`, [n.sale])
    check("dates : une annulation garde la date du jour", c.ok)
  })
}
// ------------------------------------------------------------------ Vente + facture : une seule sortie de stock
await as("admin", async () => {
  await q(`insert into public.stock_movements (product_id, type, quantity, to_location_id, reason) values ('p2', 'entree', 10, 's1', 'Test vente facturée')`)
  const sale = (id, extra = {}) => JSON.stringify({ id, number: "", date: "2026-11-02", boutique_id: "s1", seller_id: "e1", client_id: "cl1", channel: "boutique", payment_method: "especes", status: "livree", items: [{ productId: "p2", description: "Glycéro", quantity: 3, unitPrice: 17800, discount: 0 }], ...extra })
  const out = async (ref) => (await q(`select coalesce(sum(case when type = 'sortie' then quantity else -quantity end), 0)::int n from public.stock_movements where reference = $1`, [ref]))[0].n
  const [{ s: a }] = await q(`select public.create_sale($1::jsonb, true) as s`, [sale("vstk1")])
  const [inv] = await q(`select number from public.invoices where sale_id = 'vstk1'`)
  check("vente facturée : 3 unités sorties une seule fois", (await out(a.number)) === 3 && (await out(inv.number)) === 0, `${await out(a.number)} / ${await out(inv.number)}`)
  check("vente facturée : seconde facture refusée", /déjà facturée/.test((await fails(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, sale_id) values ('', 'cl1', 's1', '2026-11-02', '2026-11-02', $1::jsonb, 'emise', 0, 'vstk1')`, [line(10000, "p2")])) ?? ""))

  // Facture créée après coup (bouton « Générer la facture », formulaire Facturation)
  const [{ s: b }] = await q(`select public.create_sale($1::jsonb) as s`, [sale("vstk2")])
  const [f] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, sale_id) values ('', 'cl1', 's2', '2026-11-02', '2026-11-30', $1::jsonb, 'emise', 0, 'vstk2') returning number, items, boutique_id`, [line(10000, "p1")])
  const [linked] = await q(`select invoice_id is not null ok from public.sales where id = 'vstk2'`)
  check("facture d'une vente existante : stock non touché, articles et boutique de la vente", (await out(b.number)) === 3 && (await out(f.number)) === 0 && f.items[0].productId === "p2" && f.boutique_id === "s1" && linked.ok, JSON.stringify({ items: f.items, b: f.boutique_id }))
  check("facture : lien avec la vente non modifiable", !!(await fails(`update public.invoices set sale_id = null where number = $1`, [f.number])))
  await q(`select public.cancel_sale('vstk2')`)
  check("annulation de la vente facturée : stock rendu une fois", (await out(b.number)) === 0, String(await out(b.number)))
})
// Reprise des avances par le script 13 (proforma saisie avant la mise à jour : sans automatisme)
await q(`insert into public.quotes (id, number, client_id, date, valid_until, items, status, owner_id, advances) values ('dold', 'OLD/2026/10', 'cl3', '2026-10-01', '2026-10-31', $1::jsonb, 'envoye', 'e4', $2::jsonb)`, [line(20000), JSON.stringify([{ label: "Avance", date: "2026-10-02", amount: 5000 }])])
const [acct] = await q(`select app.expense_account('parking') p, app.expense_account('chantier') c`)
check("dépenses : parking et chantier imputés (612 / 605)", acct.p === "612" && acct.c === "605", JSON.stringify(acct))
await db.exec(readFileSync(new URL("11_depenses_et_factures_de_vente.sql", SQL), "utf8"))
await db.exec(readFileSync(new URL("11_depenses_et_factures_de_vente.sql", SQL), "utf8"))
check("script 11 exécuté deux fois sans erreur", true)
await db.exec(readFileSync(new URL("12_proforma_vers_facture.sql", SQL), "utf8"))
await db.exec(readFileSync(new URL("12_proforma_vers_facture.sql", SQL), "utf8"))
check("script 12 exécuté deux fois sans erreur", true)
await db.exec(readFileSync(new URL("13_avances_et_livraisons.sql", SQL), "utf8"))
await db.exec(readFileSync(new URL("13_avances_et_livraisons.sql", SQL), "utf8"))
{
  const c = await q(`select amount::int, location_id from public.cash_movements where quote_id = 'dold'`)
  const j = await q(`select 1 from public.journal_entries where label = 'Avance proforma OLD/2026/10'`)
  check("script 13 (deux fois) : avances des proformas non facturées enregistrées une fois", c.length === 1 && c[0].amount === 5000 && j.length === 1, JSON.stringify({ c, j: j.length }))
}
// ------------------------------------------------------------------ Avances : saisie, modification, suppression
await as("com", async () => {
  const adv = (a) => JSON.stringify(a)
  const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id, advances) values ('', 'cl1', '2026-11-05', '2026-12-05', $1::jsonb, 'envoye', 'e3', $2::jsonb) returning id, number`, [line(100000), adv([{ label: "Acompte", date: "2026-11-06", amount: 40000, boutiqueId: "s2" }, { label: "Virement", date: "2026-11-07", amount: 10000, method: "virement" }])])
  await db.exec("reset role")
  const cash = async () => q(`select amount::int, location_id from public.cash_movements where quote_id = $1 and kind = 'avance'`, [d.id])
  const jrn = async () => q(`select journal, lines from public.journal_entries where label = $1 order by journal`, ["Avance proforma " + d.number])
  let c = await cash()
  let j = await jrn()
  check("avance en espèces : caisse choisie (s2) ; virement : banque sans caisse", c.length === 1 && c[0].location_id === "s2" && c[0].amount === 40000 && j.length === 2 && j[0].journal === "BQ" && j[0].lines[0].account === "521", JSON.stringify({ c, j }))
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.com}', false);`)
  await q(`update public.quotes set advances = $2::jsonb where id = $1`, [d.id, adv([{ label: "Acompte", date: "2026-11-06", amount: 45000, boutiqueId: "s2" }])])
  await db.exec("reset role")
  c = await cash()
  j = await jrn()
  check("avance modifiée : caisse et écritures refaites", c.length === 1 && c[0].amount === 45000 && j.length === 1, JSON.stringify({ c, j }))
  const [cm] = await q(`select id from public.cash_movements where quote_id = $1`, [d.id])
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.admin}', false);`)
  check("caisse : une avance se corrige sur sa proforma", /proforma/.test((await fails(`select public.delete_cash_movement($1)`, [cm.id])) ?? ""))
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.com}', false);`)
  await q(`delete from public.quotes where id = $1`, [d.id])
  await db.exec("reset role")
  c = await cash()
  j = await jrn()
  check("proforma non facturée supprimée : ses avances quittent caisse et écritures", c.length === 0 && j.length === 0, JSON.stringify({ c, j }))
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${U.com}', false);`)
})
await as("cais", async () => {
  const [inv] = await q(`select id from public.invoices where boutique_id = 's1' and status in ('emise', 'partielle') limit 1`)
  check("règlement « repris d'avance » refusé hors facturation de proforma", /Seule la facturation/.test((await fails(`insert into public.payments (invoice_id, date, amount, method, reference, from_advance) values ($1, '2026-11-08', 100, 'especes', 'x', true)`, [inv.id])) ?? ""))
})
// ------------------------------------------------------------------ Bons de livraison
await as("admin", async () => {
  await q(`insert into public.stock_movements (product_id, type, quantity, to_location_id, reason) values ('p1', 'entree', 20, 's1', 'Test livraisons')`)
  const lvl = async () => (await q(`select quantity::int n from public.stock_levels where product_id = 'p1' and location_id = 's1'`))[0].n
  const start = await lvl()
  const items = JSON.stringify([{ productId: "p1", description: "Acrylique", quantity: 5, unitPrice: 38500, discount: 0 }, { productId: "", custom: true, description: "Main d'œuvre", quantity: 1, unitPrice: 50000, discount: 0 }])
  const [f] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid, delivery_mode) values ('', 'cl1', 's1', '2026-11-10', '2026-12-10', $1::jsonb, 'emise', 0, 'livraisons') returning id, number, stock_moved`, [items])
  check("facture « livraisons » : rien ne sort à l'émission", (await lvl()) === start && f.stock_moved === false, String(await lvl()))
  const [{ bl }] = await q(`select public.create_delivery($1::jsonb) as bl`, [JSON.stringify({ invoiceId: f.id, date: "2026-11-12", items: [{ productId: "p1", quantity: 2 }], receivedBy: "Chef de chantier" })])
  const [mv] = await q(`select date::date::text d, reference from public.stock_movements where reason = $1`, ["Livraison " + bl.number])
  check("bon de livraison : 2 unités sorties à sa date", (await lvl()) === start - 2 && /^BL-2026-\d{5}$/.test(bl.number) && mv?.d === "2026-11-12" && mv.reference === f.number, JSON.stringify({ n: bl.number, mv }))
  check("bon de livraison : pas plus que le reste à livrer", /reste 3/.test((await fails(`select public.create_delivery($1::jsonb)`, [JSON.stringify({ invoiceId: f.id, items: [{ productId: "p1", quantity: 4 }] })])) ?? ""))
  check("facture livrée : annulation refusée", /bons de livraison/.test((await fails(`update public.invoices set status = 'annulee' where id = $1`, [f.id])) ?? ""))
  check("facture livrée : quantité sous le livré refusée", /déjà livré/.test((await fails(`select public.update_invoice($1, $2::jsonb)`, [f.id, JSON.stringify({ items: [{ productId: "p1", description: "Acrylique", quantity: 1, unitPrice: 38500, discount: 0 }] })])) ?? ""))
  check("facture livrée : suppression refusée", /bons de livraison/.test((await fails(`select public.delete_invoice($1)`, [f.id])) ?? ""))
  await q(`select public.create_delivery($1::jsonb)`, [JSON.stringify({ invoiceId: f.id, date: "2026-11-20", items: [{ productId: "p1", quantity: 3 }] })])
  check("livraisons successives : les 5 unités sorties une seule fois", (await lvl()) === start - 5, String(start - (await lvl())))
  await q(`select public.delete_delivery($1)`, [bl.id])
  check("bon supprimé : stock rendu", (await lvl()) === start - 3, String(start - (await lvl())))
  const [imm] = await q(`insert into public.invoices (number, client_id, boutique_id, date, due_date, items, status, amount_paid) values ('', 'cl1', 's1', '2026-11-10', '2026-12-10', $1::jsonb, 'emise', 0) returning id`, [line(38500, "p1")])
  check("facture à livraison immédiate : pas de bon de livraison", /à l'émission/.test((await fails(`select public.create_delivery($1::jsonb)`, [JSON.stringify({ invoiceId: imm.id, items: [{ productId: "p1", quantity: 1 }] })])) ?? ""))
  check("mode de livraison figé après émission", /ne change plus/.test((await fails(`update public.invoices set delivery_mode = 'livraisons' where id = $1`, [imm.id])) ?? ""))
  const [d] = await q(`insert into public.quotes (number, client_id, date, valid_until, items, status, owner_id) values ('', 'cl1', '2026-11-05', '2026-12-05', $1::jsonb, 'accepte', 'e1') returning id`, [line(38500, "p1")])
  const before = await lvl()
  const [{ i }] = await q(`select public.convert_quote_to_invoice($1, 's1', 'livraisons') as i`, [d.id])
  check("proforma → facture à livrer au fil du chantier : stock intact", i.delivery_mode === "livraisons" && (await lvl()) === before, i.delivery_mode)
})
await as("com", async () => {
  const [f] = await q(`select id from public.invoices where delivery_mode = 'livraisons' limit 1`)
  check("bon de livraison : refusé hors caisse de la boutique", !f || /Accès refusé/.test((await fails(`select public.create_delivery($1::jsonb)`, [JSON.stringify({ invoiceId: f.id, items: [{ productId: "p1", quantity: 1 }] })])) ?? ""))
})
await as("cais", async () => {
  const [f] = await q(`select id from public.invoices where delivery_mode = 'livraisons' and boutique_id = 's1' and status <> 'annulee' order by number limit 1`)
  const [{ bl }] = await q(`select public.create_delivery($1::jsonb) as bl`, [JSON.stringify({ invoiceId: f.id, items: [{ productId: "p1", quantity: 1 }] })])
  const seen = await q(`select id from public.delivery_notes where id = $1`, [bl.id])
  check("caissière : livre une facture de sa boutique et voit le bon", seen.length === 1)
})
await as("susp", async () => {
  check("compte suspendu : plus aucun accès", (await q(`select id from public.products`)).length === 0 && (await q(`select id from public.clients`)).length === 0)
})

console.log(`\nRésultat : ${ok} réussis, ${ko} échoués`)
await db.close()
process.exit(ko ? 1 : 0)
