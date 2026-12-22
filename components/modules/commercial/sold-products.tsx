"use client"

import * as React from "react"
import { LuBoxes, LuCircleDollarSign, LuPackage, LuShoppingBag } from "react-icons/lu"

import { Card, CardContent } from "@/components/ui/card"
import { ChartCard } from "@/components/shared/chart-card"
import { RankingBars } from "@/components/shared/charts"
import { DataTable, type Column } from "@/components/shared/data-table"
import { DescriptionList, DetailSection, DetailSheet } from "@/components/shared/detail-sheet"
import { FilterBar } from "@/components/shared/filter-bar"
import { StatCard, StatGrid } from "@/components/shared/stat-card"
import { useFilters, type FilterConfig } from "@/hooks/use-filters"
import { useLookups } from "@/hooks/use-lookups"
import { useModuleAccess, useScopedData } from "@/hooks/use-access"
import { useTransientState } from "@/hooks/use-transient-state"
import { lineSubtotal } from "@/lib/calc"
import { formatDate, formatMoney, formatNumber, formatPercent } from "@/lib/format"
import { paymentMethod, saleChannel, toOptions } from "@/lib/labels"
import type { Sale } from "@/lib/types"

/** Une ligne d'article vendue, avec le contexte de sa vente. */
type SoldLine = {
  id: string
  saleNumber: string
  date: string
  boutiqueId: string
  sellerId: string
  clientId: string
  channel: Sale["channel"]
  paymentMethod: Sale["paymentMethod"]
  /** Article du catalogue, ou `libre:<désignation>` pour une ligne libre */
  key: string
  productId: string
  label: string
  categoryId: string
  quantity: number
  unitPrice: number
  discount: number
  amount: number
  cost: number
}

/** Totaux d'un produit sur les lignes filtrées. */
type ProductRow = {
  key: string
  productId: string
  label: string
  categoryId: string
  quantity: number
  sales: number
  amount: number
  margin: number
  avgPrice: number
  lastDate: string
  lines: SoldLine[]
}

const FREE = "__libre__"

export function SoldProducts() {
  const { sales } = useScopedData(["sales"])
  const acc = useModuleAccess("ventes")
  const { productById, categoryOptions, categoryName, shopOptions, shopName, employeeOptions, employeeName, clientOptions, clientName } = useLookups([
    "productById",
    "categoryOptions",
    "categoryName",
    "shopOptions",
    "shopName",
    "employeeOptions",
    "employeeName",
    "clientOptions",
    "clientName",
  ])
  const [viewingKey, setViewingKey] = useTransientState<string | null>(null)

  // Seules les ventes validées comptent (ni brouillons, ni annulations)
  const lines = React.useMemo<SoldLine[]>(
    () =>
      sales
        .filter((s) => s.status !== "brouillon" && s.status !== "annulee")
        .flatMap((s) =>
          s.items.map((i, n) => {
            const p = i.productId ? productById.get(i.productId) : undefined
            return {
              id: `${s.id}:${n}`,
              saleNumber: s.number,
              date: s.date,
              boutiqueId: s.boutiqueId,
              sellerId: s.sellerId,
              clientId: s.clientId ?? "",
              channel: s.channel,
              paymentMethod: s.paymentMethod,
              key: i.productId || `libre:${i.description}`,
              productId: i.productId,
              label: p?.name ?? (i.productId ? i.description || "Produit supprimé" : `${i.description} (ligne libre)`),
              categoryId: p?.categoryId ?? FREE,
              quantity: i.quantity,
              unitPrice: i.unitPrice,
              discount: i.discount,
              amount: lineSubtotal(i),
              cost: i.quantity * (p?.purchasePrice ?? 0),
            }
          })
        ),
    [sales, productById]
  )

  const productOptions = React.useMemo(() => {
    const m = new Map<string, string>()
    lines.forEach((l) => m.set(l.key, l.label))
    return [...m].map(([value, label]) => ({ value, label })).sort((a, b) => a.label.localeCompare(b.label, "fr"))
  }, [lines])

  const config = React.useMemo<FilterConfig<SoldLine>>(
    () => ({
      search: { placeholder: "Produit, n° de vente, client…", fields: (l) => [l.label, l.saleNumber, l.clientId ? clientName(l.clientId) : "comptoir"] },
      date: { label: "Date de vente", accessor: (l) => l.date, defaultPreset: "6m" },
      facets: [
        { id: "product", label: "Produit", options: productOptions, accessor: (l) => l.key },
        { id: "category", label: "Catégorie", options: [...categoryOptions, { value: FREE, label: "Lignes libres" }], accessor: (l) => l.categoryId },
        ...(acc.global ? [{ id: "boutique", label: "Boutique", options: shopOptions, accessor: (l: SoldLine) => l.boutiqueId }] : []),
        ...(acc.scope !== "own" ? [{ id: "seller", label: "Vendeur", options: employeeOptions, accessor: (l: SoldLine) => l.sellerId }] : []),
        { id: "client", label: "Client", options: [{ value: "", label: "Client comptoir" }, ...clientOptions], accessor: (l) => l.clientId },
        { id: "channel", label: "Canal", options: toOptions(saleChannel), accessor: (l) => l.channel },
        { id: "payment", label: "Paiement", options: toOptions(paymentMethod), accessor: (l) => l.paymentMethod },
      ],
      ranges: [
        { id: "quantity", label: "Quantité par ligne", unit: "unités", accessor: (l) => l.quantity },
        { id: "unitPrice", label: "Prix unitaire", unit: "FCFA", accessor: (l) => l.unitPrice },
      ],
    }),
    [productOptions, categoryOptions, shopOptions, employeeOptions, clientOptions, clientName, acc.global, acc.scope]
  )
  const filters = useFilters(lines, config)

  const rows = React.useMemo<ProductRow[]>(() => {
    const m = new Map<string, ProductRow & { saleSet: Set<string> }>()
    for (const l of filters.filtered) {
      let r = m.get(l.key)
      if (!r) {
        r = { key: l.key, productId: l.productId, label: l.label, categoryId: l.categoryId, quantity: 0, sales: 0, amount: 0, margin: 0, avgPrice: 0, lastDate: l.date, lines: [], saleSet: new Set() }
        m.set(l.key, r)
      }
      r.quantity += l.quantity
      r.amount += l.amount
      r.margin += l.amount - l.cost
      r.saleSet.add(l.saleNumber)
      r.lines.push(l)
      if (l.date > r.lastDate) r.lastDate = l.date
    }
    return [...m.values()].map(({ saleSet, ...r }) => ({
      ...r,
      sales: saleSet.size,
      avgPrice: r.quantity ? r.amount / r.quantity : 0,
      lines: r.lines.sort((a, b) => b.date.localeCompare(a.date) || b.saleNumber.localeCompare(a.saleNumber)),
    }))
  }, [filters.filtered])

  const k = React.useMemo(() => {
    const amount = rows.reduce((s, r) => s + r.amount, 0)
    return {
      quantity: rows.reduce((s, r) => s + r.quantity, 0),
      products: rows.length,
      amount,
      sales: new Set(filters.filtered.map((l) => l.saleNumber)).size,
    }
  }, [rows, filters.filtered])
  const topQuantity = React.useMemo(
    () => [...rows].sort((a, b) => b.quantity - a.quantity).slice(0, 8).map((r) => ({ label: r.label, value: r.quantity, sub: formatMoney(r.amount, { compact: true }) })),
    [rows]
  )

  const viewing = viewingKey ? rows.find((r) => r.key === viewingKey) ?? null : null
  const catLabel = (id: string) => (id === FREE ? "Ligne libre" : categoryName(id))

  const columns: Column<ProductRow>[] = [
    { id: "product", header: "Produit", accessor: (r) => r.label, cell: (r) => <span className="font-medium">{r.label}</span>, className: "min-w-[200px] max-w-[320px] truncate" },
    { id: "category", header: "Catégorie", accessor: (r) => catLabel(r.categoryId), hideOnMobile: true },
    {
      id: "quantity",
      header: "Qté vendue",
      accessor: (r) => r.quantity,
      cell: (r) => <span className="font-semibold">{formatNumber(r.quantity)}</span>,
      align: "right",
      exportType: "number",
      footer: (rs) => formatNumber(rs.reduce((s, r) => s + r.quantity, 0)),
    },
    { id: "sales", header: "Nb ventes", accessor: (r) => r.sales, align: "right", exportType: "number", hideOnMobile: true },
    { id: "avgPrice", header: "Prix moyen", accessor: (r) => r.avgPrice, cell: (r) => formatMoney(r.avgPrice), align: "right", exportType: "money", hideOnMobile: true },
    { id: "amount", header: "CA", accessor: (r) => r.amount, cell: (r) => formatMoney(r.amount), align: "right", exportType: "money", footer: (rs) => formatMoney(rs.reduce((s, r) => s + r.amount, 0)) },
    { id: "margin", header: "Marge brute", accessor: (r) => r.margin, cell: (r) => formatMoney(r.margin), align: "right", exportType: "money", hideOnMobile: true, defaultHidden: true, footer: (rs) => formatMoney(rs.reduce((s, r) => s + r.margin, 0)) },
    { id: "lastDate", header: "Dernière vente", accessor: (r) => r.lastDate, cell: (r) => formatDate(r.lastDate), exportType: "date", hideOnMobile: true },
  ]

  return (
    <div className="flex flex-col gap-6">
      <Card>
        <CardContent>
          <FilterBar filters={filters} />
        </CardContent>
      </Card>
      <StatGrid>
        <StatCard index={0} label="Quantité vendue" value={formatNumber(k.quantity)} icon={LuBoxes} hint="unités, hors brouillons et annulations" />
        <StatCard index={1} label="Produits vendus" value={formatNumber(k.products)} icon={LuPackage} tone="blue" hint="références distinctes" />
        <StatCard index={2} label="Ventes concernées" value={formatNumber(k.sales)} icon={LuShoppingBag} tone="orange" />
        <StatCard index={3} label="Chiffre d'affaires" value={formatMoney(k.amount, { compact: true })} icon={LuCircleDollarSign} tone="green" />
      </StatGrid>
      <div className="grid grid-cols-1 gap-4 xl:grid-cols-3">
        <ChartCard title="Plus fortes quantités" description="Unités vendues sur la sélection">
          <RankingBars items={topQuantity} formatter={(v) => `${formatNumber(v)} u.`} color="var(--chart-2)" />
        </ChartCard>
        <Card className="xl:col-span-2">
          <CardContent>
            <DataTable
              data={rows}
              columns={columns}
              getRowId={(r) => r.key}
              onRowClick={(r) => setViewingKey(r.key)}
              defaultSort={{ id: "quantity", desc: true }}
              emptyTitle="Aucun produit vendu sur la sélection"
              exportOptions={{
                filename: "produits-vendus",
                title: "Quantités vendues par produit",
                subtitle: filters.describe(),
                summary: [
                  { label: "Quantité vendue", value: formatNumber(k.quantity) },
                  { label: "Produits", value: formatNumber(k.products) },
                  { label: "CA", value: formatMoney(k.amount) },
                ],
              }}
            />
          </CardContent>
        </Card>
      </div>

      <DetailSheet
        open={!!viewing}
        onOpenChange={(o) => !o && setViewingKey(null)}
        title={viewing?.label}
        description={viewing ? `${catLabel(viewing.categoryId)} · ${filters.describe()}` : undefined}
        wide
      >
        {viewing && (
          <div className="flex flex-col">
            <DetailSection title="Synthèse">
              <DescriptionList
                items={[
                  { label: "Quantité vendue", value: formatNumber(viewing.quantity) },
                  { label: "Nombre de ventes", value: formatNumber(viewing.sales) },
                  { label: "Chiffre d'affaires", value: formatMoney(viewing.amount) },
                  { label: "Prix moyen", value: formatMoney(viewing.avgPrice) },
                  { label: "Marge brute", value: `${formatMoney(viewing.margin)} (${formatPercent(viewing.amount ? (viewing.margin / viewing.amount) * 100 : 0)})` },
                  { label: "Dernière vente", value: formatDate(viewing.lastDate) },
                ]}
              />
            </DetailSection>
            <DetailSection title={`Détail des ventes (${viewing.lines.length})`}>
              <div className="overflow-x-auto rounded-lg border">
                <table className="w-full text-sm">
                  <thead className="bg-muted/50 text-xs text-muted-foreground">
                    <tr>
                      <th className="px-3 py-2 text-left font-medium">Date</th>
                      <th className="px-3 py-2 text-left font-medium">Vente</th>
                      <th className="px-3 py-2 text-left font-medium">Client · Boutique</th>
                      <th className="px-3 py-2 text-right font-medium">Qté</th>
                      <th className="px-3 py-2 text-right font-medium">P.U.</th>
                      <th className="px-3 py-2 text-right font-medium">Total</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y">
                    {viewing.lines.map((l) => (
                      <tr key={l.id}>
                        <td className="px-3 py-2 whitespace-nowrap">{formatDate(l.date)}</td>
                        <td className="px-3 py-2 font-medium whitespace-nowrap">{l.saleNumber}</td>
                        <td className="px-3 py-2">
                          <div>{clientName(l.clientId || null)}</div>
                          <div className="text-xs text-muted-foreground">{shopName(l.boutiqueId)} · {employeeName(l.sellerId)}</div>
                        </td>
                        <td className="px-3 py-2 text-right font-medium tabular">{formatNumber(l.quantity)}</td>
                        <td className="px-3 py-2 text-right whitespace-nowrap tabular">
                          {formatMoney(l.unitPrice, { currency: false })}
                          {l.discount ? <div className="text-xs text-muted-foreground">−{l.discount} %</div> : null}
                        </td>
                        <td className="px-3 py-2 text-right whitespace-nowrap tabular">{formatMoney(l.amount, { currency: false })}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </DetailSection>
          </div>
        )}
      </DetailSheet>
    </div>
  )
}
