"use client"

import * as React from "react"
import Link from "next/link"
import { useSearchParams } from "next/navigation"
import { format } from "date-fns"
import { fr } from "date-fns/locale"
import {
  LuArrowRightLeft,
  LuBoxes,
  LuExternalLink,
  LuFilter,
  LuHistory,
  LuPackageMinus,
  LuPackagePlus,
  LuScale,
} from "react-icons/lu"

import { Button } from "@/components/ui/button"
import { Card, CardContent } from "@/components/ui/card"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { ChartCard } from "@/components/shared/chart-card"
import { TimeBarChart, bucketByPeriod } from "@/components/shared/charts"
import { DataTable, type Column } from "@/components/shared/data-table"
import { DescriptionList, DetailSection, DetailSheet } from "@/components/shared/detail-sheet"
import { FilterBar } from "@/components/shared/filter-bar"
import { Page, PageHeader } from "@/components/shared/page"
import { StatCard, StatGrid } from "@/components/shared/stat-card"
import { StatusBadge } from "@/components/shared/status-badge"
import { DocumentLines } from "@/components/modules/commercial/document-lines"
import { useFilters, type FilterConfig } from "@/hooks/use-filters"
import { useLookups } from "@/hooks/use-lookups"
import { useCurrentUser, useModuleAccess, useScopedData } from "@/hooks/use-access"
import { useTransientState } from "@/hooks/use-transient-state"
import { documentTotals, invoiceStatus as computeInvoiceStatus } from "@/lib/calc"
import { formatDate, formatDateTime, formatMoney, formatNumber, toDate } from "@/lib/format"
import { inventoryStatus, invoiceStatus, movementType, productUnit, saleStatus, toOptions } from "@/lib/labels"
import { useCollection } from "@/lib/store"
import type { StockMovement } from "@/lib/types"
import { cn } from "@/lib/utils"

/** D'où vient le mouvement (déduit du motif enregistré par la base). */
const SOURCES = {
  vente: "Vente",
  facture: "Facture",
  livraison: "Bon de livraison",
  inventaire: "Inventaire",
  fiche: "Fiche produit",
  manuel: "Saisie manuelle",
} as const
type Source = keyof typeof SOURCES

function sourceOf(m: StockMovement): Source {
  if (["Vente comptoir", "Modification de vente", "Annulation de vente"].includes(m.reason)) return "vente"
  if (["Vente sur facture", "Modification de facture", "Annulation de facture", "Suppression de facture"].includes(m.reason)) return "facture"
  if (m.reason.startsWith("Livraison BL-") || m.reason.startsWith("Annulation livraison BL-")) return "livraison"
  if (m.reason.startsWith("Inventaire ") && m.reference && m.reason.startsWith(`Inventaire ${m.reference}`)) return "inventaire"
  if (m.reason === "Mise à jour depuis la fiche produit") return "fiche"
  return "manuel"
}

/** Variation du stock d'un site causée par un mouvement. */
function effectOn(m: StockMovement, site: string) {
  let d = 0
  if (m.type === "entree" && m.toLocationId === site) d += m.quantity
  if (m.type === "ajustement" && m.toLocationId === site) d += m.quantity
  if ((m.type === "sortie" || m.type === "transfert") && m.fromLocationId === site) d -= m.quantity
  if (m.type === "transfert" && m.toLocationId === site) d += m.quantity
  return d
}

/** Sites touchés par un mouvement. */
const sitesOf = (m: StockMovement) => [m.fromLocationId, m.toLocationId].filter((s): s is string => !!s && effectOn(m, s) !== 0)

type Balance = { site: string; before: number; change: number; after: number }
type Row = StockMovement & { source: Source; productLabel: string; categoryId: string; balances: Balance[] }

const byDateDesc = (a: StockMovement, b: StockMovement) => b.date.localeCompare(a.date) || b.id.localeCompare(a.id)
const fullDate = (iso: string) => {
  const d = toDate(iso)
  return d ? format(d, "EEEE d MMMM yyyy 'à' HH:mm:ss", { locale: fr }) : "—"
}

export default function StockHistoryPage() {
  const acc = useModuleAccess("stock")
  const me = useCurrentUser()
  const { stockMovements: movements, stockLevels: levels } = useScopedData(["stockMovements", "stockLevels"])
  const { productById, productOptions, categoryOptions, categoryName, locationName, locationOptions, employeeName, employeeOptions, clientName, shopName } = useLookups([
    "productById",
    "productOptions",
    "categoryOptions",
    "categoryName",
    "locationName",
    "locationOptions",
    "employeeName",
    "employeeOptions",
    "clientName",
    "shopName",
  ])
  const [site, setSite] = React.useState("all")
  const [viewingId, setViewingId] = useTransientState<string | null>(null)

  /**
   * Stock avant / après chaque mouvement, par site : on part du niveau actuel
   * et on remonte le temps mouvement par mouvement.
   */
  const rows = React.useMemo<Row[]>(() => {
    const known = (s: string) => acc.global || s === me?.locationId
    const current = new Map(levels.map((l) => [`${l.productId}|${l.locationId}`, l.quantity]))
    const bySite = new Map<string, StockMovement[]>()
    for (const m of movements) {
      for (const s of sitesOf(m)) {
        if (!known(s)) continue
        const key = `${m.productId}|${s}`
        const list = bySite.get(key)
        if (list) list.push(m)
        else bySite.set(key, [m])
      }
    }
    const balances = new Map<string, Balance[]>()
    for (const [key, list] of bySite) {
      const s = key.slice(key.indexOf("|") + 1)
      let after = current.get(key) ?? 0
      for (const m of list.sort(byDateDesc)) {
        const change = effectOn(m, s)
        const b = { site: s, before: after - change, change, after }
        const arr = balances.get(m.id)
        if (arr) arr.push(b)
        else balances.set(m.id, [b])
        after -= change
      }
    }
    return movements.map((m) => {
      const p = productById.get(m.productId)
      const bs = (balances.get(m.id) ?? []).sort((a, b) => (a.site === m.fromLocationId ? -1 : b.site === m.fromLocationId ? 1 : 0))
      return { ...m, source: sourceOf(m), productLabel: p?.name ?? "Produit supprimé", categoryId: p?.categoryId ?? "", balances: bs }
    })
  }, [movements, levels, productById, acc.global, me?.locationId])

  const siteRows = React.useMemo(() => (site === "all" ? rows : rows.filter((r) => r.fromLocationId === site || r.toLocationId === site)), [rows, site])

  const config = React.useMemo<FilterConfig<Row>>(
    () => ({
      search: { placeholder: "Produit, référence, motif, opérateur…", fields: (m) => [m.productLabel, m.reference, m.reason, employeeName(m.userId)] },
      date: { label: "Date du mouvement", accessor: (m) => m.date, defaultPreset: "30d" },
      facets: [
        { id: "type", label: "Type", options: toOptions(movementType), accessor: (m) => m.type },
        { id: "source", label: "Origine du mouvement", options: Object.entries(SOURCES).map(([value, label]) => ({ value, label })), accessor: (m) => m.source },
        { id: "product", label: "Produit", options: productOptions, accessor: (m) => m.productId },
        { id: "category", label: "Catégorie", options: categoryOptions, accessor: (m) => m.categoryId },
        { id: "from", label: "Site d'origine", options: locationOptions, accessor: (m) => m.fromLocationId ?? "" },
        { id: "to", label: "Site de destination", options: locationOptions, accessor: (m) => m.toLocationId ?? "" },
        { id: "user", label: "Opérateur", options: employeeOptions, accessor: (m) => m.userId ?? "" },
      ],
      ranges: [{ id: "quantity", label: "Quantité", unit: "unités", accessor: (m) => Math.abs(m.quantity) }],
    }),
    [productOptions, categoryOptions, locationOptions, employeeOptions, employeeName]
  )
  const filters = useFilters(siteRows, config)
  const data = filters.filtered

  const k = React.useMemo(() => {
    const sum = (t: StockMovement["type"]) => data.filter((m) => m.type === t).reduce((s, m) => s + m.quantity, 0)
    return { entree: sum("entree"), sortie: sum("sortie"), transfert: sum("transfert"), ajustement: sum("ajustement") }
  }, [data])
  const trend = React.useMemo(
    () =>
      bucketByPeriod(
        data,
        (m) => m.date.slice(0, 10),
        {
          entree: (m) => (m.type === "entree" ? m.quantity : 0),
          sortie: (m) => (m.type === "sortie" ? m.quantity : 0),
          transfert: (m) => (m.type === "transfert" ? m.quantity : 0),
          ajustement: (m) => (m.type === "ajustement" ? Math.abs(m.quantity) : 0),
        },
        filters.state.date
      ),
    [data, filters.state.date]
  )

  /** Solde affiché dans le tableau : celui du site choisi, sinon le premier site touché. */
  const shown = (m: Row) => m.balances.find((b) => b.site === site) ?? m.balances[0]
  // Sortie : négative ; ajustement : signé ; entrée et transfert : positifs
  const signed = (m: Row) => (m.type === "sortie" ? -m.quantity : m.quantity)
  const qtyLabel = (m: Row) => (m.type === "transfert" ? formatNumber(m.quantity) : `${signed(m) > 0 ? "+" : "−"}${formatNumber(Math.abs(signed(m)))}`)
  const sitesLabel = (m: Row) =>
    m.type === "transfert" ? `${locationName(m.fromLocationId)} → ${locationName(m.toLocationId)}` : locationName(m.toLocationId ?? m.fromLocationId)

  const columns: Column<Row>[] = [
    {
      id: "date",
      header: "Date et heure",
      accessor: (m) => m.date,
      cell: (m) => (
        <div className="whitespace-nowrap">
          <div>{formatDate(m.date)}</div>
          <div className="text-xs text-muted-foreground">{formatDate(m.date, "HH:mm:ss")}</div>
        </div>
      ),
      exportValue: (m) => formatDate(m.date, "dd/MM/yyyy HH:mm:ss"),
    },
    { id: "type", header: "Type", accessor: (m) => movementType[m.type].label, cell: (m) => <StatusBadge def={movementType[m.type]} /> },
    {
      id: "product",
      header: "Produit",
      accessor: (m) => m.productLabel,
      cell: (m) => (
        <div className="min-w-0">
          <div className="truncate font-medium">{m.productLabel}</div>
          <div className="truncate text-xs text-muted-foreground">{categoryName(m.categoryId)}</div>
        </div>
      ),
      className: "min-w-[180px] max-w-[260px]",
    },
    {
      id: "quantity",
      header: "Qté",
      accessor: (m) => signed(m),
      cell: (m) => (
        <span className={cn("font-semibold tabular", m.type === "transfert" ? "text-info" : signed(m) > 0 ? "text-success" : "text-destructive")}>{qtyLabel(m)}</span>
      ),
      align: "right",
      exportType: "number",
    },
    { id: "sites", header: "Site", accessor: (m) => sitesLabel(m), className: "max-w-[220px] truncate", hideOnMobile: true },
    {
      id: "balance",
      header: "Stock avant → après",
      accessor: (m) => shown(m)?.after ?? null,
      cell: (m) => {
        const b = shown(m)
        return b ? (
          <span className="whitespace-nowrap tabular">
            <span className="text-muted-foreground">{formatNumber(b.before)}</span> → <span className="font-medium">{formatNumber(b.after)}</span>
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        )
      },
      exportValue: (m) => {
        const b = shown(m)
        return b ? `${b.before} → ${b.after}` : ""
      },
      align: "right",
      hideOnMobile: true,
    },
    { id: "source", header: "Origine", accessor: (m) => SOURCES[m.source], hideOnMobile: true },
    { id: "reason", header: "Motif", accessor: (m) => m.reason, className: "max-w-[220px] truncate", hideOnMobile: true },
    { id: "reference", header: "Référence", accessor: (m) => m.reference ?? "", cell: (m) => (m.reference ? <span className="font-medium whitespace-nowrap">{m.reference}</span> : <span className="text-muted-foreground">—</span>) },
    { id: "user", header: "Opérateur", accessor: (m) => (m.userId ? employeeName(m.userId) : "Système"), hideOnMobile: true },
  ]

  const viewing = viewingId ? rows.find((r) => r.id === viewingId) ?? null : null

  return (
    <Page>
      <React.Suspense fallback={null}>
        <ParamsListener
          onParams={(product, location) => {
            if (product) filters.setFacet("product", [product])
            if (location) setSite(location)
            if (product || location) filters.setDate(undefined)
          }}
        />
      </React.Suspense>
      <PageHeader
        icon={LuHistory}
        title="Historique du stock"
        description="Chaque entrée, sortie, transfert et ajustement, avec la date et l'heure, le stock avant et après, le document et l'opérateur."
        actions={
          <Button variant="outline" asChild>
            <Link href="/stock">
              <LuBoxes /> Niveaux de stock
            </Link>
          </Button>
        }
      />
      <Card>
        <CardContent className="flex flex-col gap-3">
          {(acc.global || locationOptions.length > 1) && (
            <div className="flex flex-wrap items-center gap-2">
              <span className="text-sm text-muted-foreground">Site</span>
              <Select value={site} onValueChange={setSite}>
                <SelectTrigger className="w-64"><SelectValue /></SelectTrigger>
                <SelectContent>
                  <SelectItem value="all">Tous les sites</SelectItem>
                  {locationOptions.map((l) => <SelectItem key={l.value} value={l.value}>{l.label} · {l.hint}</SelectItem>)}
                </SelectContent>
              </Select>
              <span className="text-xs text-muted-foreground">Le stock avant / après affiché est celui de ce site.</span>
            </div>
          )}
          <FilterBar filters={filters} />
        </CardContent>
      </Card>
      <StatGrid>
        <StatCard index={0} label="Entrées" value={formatNumber(k.entree)} icon={LuPackagePlus} tone="green" hint="unités reçues" />
        <StatCard index={1} label="Sorties" value={formatNumber(k.sortie)} icon={LuPackageMinus} tone="red" hint="unités sorties (ventes comprises)" />
        <StatCard index={2} label="Transferts" value={formatNumber(k.transfert)} icon={LuArrowRightLeft} tone="blue" hint="unités transférées" />
        <StatCard index={3} label="Ajustements" value={`${k.ajustement > 0 ? "+" : ""}${formatNumber(k.ajustement)}`} icon={LuScale} tone="orange" hint={`${formatNumber(data.length)} mouvement(s) au total`} />
      </StatGrid>
      <ChartCard title="Flux de stock" description={`Unités par ${trend.granularity}`}>
        <TimeBarChart
          data={trend.data}
          formatter={(v) => `${formatNumber(v)} u.`}
          series={[
            { key: "entree", label: "Entrées", color: "var(--chart-1)" },
            { key: "sortie", label: "Sorties", color: "var(--chart-2)" },
            { key: "transfert", label: "Transferts", color: "var(--chart-3)" },
            { key: "ajustement", label: "Ajustements", color: "var(--chart-4)" },
          ]}
        />
      </ChartCard>
      <Card>
        <CardContent>
          <DataTable
            data={data}
            columns={columns}
            getRowId={(m) => m.id}
            onRowClick={(m) => setViewingId(m.id)}
            defaultSort={{ id: "date", desc: true }}
            emptyTitle="Aucun mouvement sur la sélection"
            exportOptions={{
              filename: "historique-stock",
              title: "Historique des mouvements de stock",
              subtitle: [site !== "all" ? `Site : ${locationName(site)}` : "", filters.describe()].filter(Boolean).join(" · "),
              summary: [
                { label: "Entrées", value: formatNumber(k.entree) },
                { label: "Sorties", value: formatNumber(k.sortie) },
                { label: "Transferts", value: formatNumber(k.transfert) },
                { label: "Mouvements", value: formatNumber(data.length) },
              ],
            }}
          />
        </CardContent>
      </Card>

      <DetailSheet
        open={!!viewing}
        onOpenChange={(o) => !o && setViewingId(null)}
        title={viewing ? `${movementType[viewing.type].label} · ${viewing.productLabel}` : ""}
        description={viewing ? fullDate(viewing.date) : undefined}
        badge={viewing && <StatusBadge def={movementType[viewing.type]} />}
        wide
        footer={
          viewing && (
            <Button
              variant="outline"
              onClick={() => {
                filters.setFacet("product", [viewing.productId])
                setViewingId(null)
              }}
            >
              <LuFilter /> Tout l&apos;historique de ce produit
            </Button>
          )
        }
      >
        {viewing && (
          <MovementDetail
            m={viewing}
            rows={rows}
            onOpen={setViewingId}
            labels={{ qty: qtyLabel(viewing), sites: sitesLabel(viewing) }}
            names={{ locationName, employeeName, categoryName, clientName, shopName }}
          />
        )}
      </DetailSheet>
    </Page>
  )
}

/** Lit `?produit=…&site=…` (lien « Voir l'historique » depuis les niveaux de stock). */
function ParamsListener({ onParams }: { onParams: (product: string | null, location: string | null) => void }) {
  const params = useSearchParams()
  const product = params.get("produit")
  const location = params.get("site")
  React.useEffect(() => {
    onParams(product, location)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [product, location])
  return null
}

function MovementDetail({
  m,
  rows,
  onOpen,
  labels,
  names,
}: {
  m: Row
  rows: Row[]
  onOpen: (id: string) => void
  labels: { qty: string; sites: string }
  names: {
    locationName: (id?: string) => string
    employeeName: (id?: string) => string
    categoryName: (id?: string | null) => string
    clientName: (id?: string | null) => string
    shopName: (id: string) => string
  }
}) {
  const { productById } = useLookups(["productById"])
  const p = productById.get(m.productId)
  // Le document lié n'est chargé qu'à l'ouverture du détail
  const sales = useCollection("sales", m.source === "vente")
  // Livraison : la référence est la facture livrée
  const invoices = useCollection("invoices", m.source === "facture" || m.source === "livraison")
  const inventories = useCollection("inventories", m.source === "inventaire")
  const sale = m.reference && m.source === "vente" ? sales.find((s) => s.number === m.reference) : undefined
  const invoice = m.reference && (m.source === "facture" || m.source === "livraison") ? invoices.find((i) => i.number === m.reference) : undefined
  const inventory = m.reference && m.source === "inventaire" ? inventories.find((i) => i.number === m.reference) : undefined

  // Mouvements voisins du même produit sur les mêmes sites
  const sites = new Set(sitesOf(m))
  const related = rows
    .filter((r) => r.productId === m.productId && sitesOf(r).some((s) => sites.has(s)))
    .sort(byDateDesc)
  const at = related.findIndex((r) => r.id === m.id)
  const around = related.slice(Math.max(0, at - 5), at + 6)

  return (
    <div className="flex flex-col">
      <DetailSection title="Mouvement">
        <DescriptionList
          items={[
            { label: "Date et heure", value: fullDate(m.date), full: true },
            { label: "Type", value: movementType[m.type].label },
            { label: "Quantité", value: `${labels.qty} ${p ? productUnit[p.unit] ?? "" : ""}`.trim() },
            { label: m.type === "transfert" ? "Trajet" : "Site", value: labels.sites },
            { label: "Origine du mouvement", value: SOURCES[m.source] },
            { label: "Motif", value: m.reason, full: true },
            { label: "Référence", value: m.reference || "—" },
            { label: "Opérateur", value: m.userId ? names.employeeName(m.userId) : "Système" },
          ]}
        />
      </DetailSection>

      <DetailSection title="Stock">
        {m.balances.length ? (
          <div className="overflow-x-auto rounded-lg border">
            <table className="w-full text-sm">
              <thead className="bg-muted/50 text-xs text-muted-foreground">
                <tr>
                  <th className="px-3 py-2 text-left font-medium">Site</th>
                  <th className="px-3 py-2 text-right font-medium">Avant</th>
                  <th className="px-3 py-2 text-right font-medium">Variation</th>
                  <th className="px-3 py-2 text-right font-medium">Après</th>
                </tr>
              </thead>
              <tbody className="divide-y">
                {m.balances.map((b) => (
                  <tr key={b.site}>
                    <td className="px-3 py-2">{names.locationName(b.site)}</td>
                    <td className="px-3 py-2 text-right tabular">{formatNumber(b.before)}</td>
                    <td className={cn("px-3 py-2 text-right font-medium tabular", b.change > 0 ? "text-success" : "text-destructive")}>
                      {b.change > 0 ? "+" : "−"}
                      {formatNumber(Math.abs(b.change))}
                    </td>
                    <td className="px-3 py-2 text-right font-semibold tabular">{formatNumber(b.after)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ) : (
          <p className="text-sm text-muted-foreground">Stock de ce site non visible avec votre profil.</p>
        )}
      </DetailSection>

      <DetailSection title="Produit">
        <DescriptionList
          items={[
            { label: "Désignation", value: p?.name ?? "Produit supprimé" },
            { label: "Catégorie", value: p ? names.categoryName(p.categoryId) : "—" },
            { label: "Marque", value: p?.brand || "—" },
            { label: "Unité", value: p ? productUnit[p.unit] ?? p.unit : "—" },
            { label: "Prix d'achat", value: p ? formatMoney(p.purchasePrice) : "—" },
            { label: "Valeur du mouvement", value: p ? formatMoney(Math.abs(m.quantity) * p.purchasePrice) : "—" },
          ]}
        />
      </DetailSection>

      {sale && (
        <DetailSection
          title={`Vente ${sale.number}`}
          actions={<OpenLink href={`/ventes?q=${encodeURIComponent(sale.number)}`} label="Ouvrir la vente" />}
        >
          <DescriptionList
            items={[
              { label: "Date de vente", value: formatDate(sale.date) },
              { label: "Statut", value: <StatusBadge def={saleStatus[sale.status]} /> },
              { label: "Client", value: names.clientName(sale.clientId) },
              { label: "Boutique", value: names.shopName(sale.boutiqueId) },
              { label: "Vendeur", value: names.employeeName(sale.sellerId) },
              { label: "Total", value: formatMoney(documentTotals(sale.items).total) },
            ]}
          />
          <DocumentLines items={sale.items} />
        </DetailSection>
      )}
      {invoice && (
        <DetailSection
          title={`Facture ${invoice.number}`}
          actions={<OpenLink href={`/facturation?q=${encodeURIComponent(invoice.number)}`} label="Ouvrir la facture" />}
        >
          <DescriptionList
            items={[
              { label: "Date de facture", value: formatDate(invoice.date) },
              { label: "Statut", value: <StatusBadge def={invoiceStatus[computeInvoiceStatus(invoice)]} /> },
              { label: "Client", value: names.clientName(invoice.clientId) },
              { label: "Boutique", value: names.shopName(invoice.boutiqueId) },
            ]}
          />
          <DocumentLines items={invoice.items} paid={invoice.amountPaid} />
        </DetailSection>
      )}
      {inventory && (
        <DetailSection title={`Inventaire ${inventory.number}`} actions={<OpenLink href="/inventaire" label="Ouvrir les inventaires" />}>
          <DescriptionList
            items={[
              { label: "Libellé", value: inventory.label, full: true },
              { label: "Date", value: formatDate(inventory.date) },
              { label: "Statut", value: <StatusBadge def={inventoryStatus[inventory.status]} /> },
              { label: "Site", value: names.locationName(inventory.locationId) },
              { label: "Validé le", value: inventory.validatedAt ? formatDateTime(inventory.validatedAt) : "—" },
              { label: "Validé par", value: inventory.validatedBy ? names.employeeName(inventory.validatedBy) : "—" },
            ]}
          />
        </DetailSection>
      )}

      <DetailSection title="Mouvements voisins du produit">
        <ul className="flex flex-col divide-y rounded-lg border">
          {around.map((r) => {
            const b = r.balances.find((x) => sites.has(x.site)) ?? r.balances[0]
            return (
              <li key={r.id}>
                <button
                  type="button"
                  onClick={() => onOpen(r.id)}
                  className={cn("flex w-full items-center gap-3 px-3 py-2 text-left text-sm hover:bg-muted/50", r.id === m.id && "bg-primary/5 font-medium")}
                >
                  <span className="w-32 shrink-0 text-xs text-muted-foreground tabular">{formatDate(r.date, "dd/MM/yyyy HH:mm")}</span>
                  <StatusBadge def={movementType[r.type]} />
                  <span className="min-w-0 flex-1 truncate">{r.reference ? `${r.reference} · ` : ""}{r.reason}</span>
                  {b && <span className="shrink-0 tabular">{formatNumber(b.before)} → {formatNumber(b.after)}</span>}
                </button>
              </li>
            )
          })}
        </ul>
      </DetailSection>
    </div>
  )
}

function OpenLink({ href, label }: { href: string; label: string }) {
  return (
    <Button variant="ghost" size="sm" asChild>
      <Link href={href}>
        <LuExternalLink /> {label}
      </Link>
    </Button>
  )
}
