"use client"

import * as React from "react"
import { LuTriangleAlert } from "react-icons/lu"

import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { FormDialog } from "@/components/shared/form-dialog"
import { stockShortage } from "@/components/forms/line-items-editor"
import { useCurrentUser } from "@/hooks/use-access"
import { useLookups } from "@/hooks/use-lookups"
import { formatDate, formatMoney } from "@/lib/format"
import { paymentMethod } from "@/lib/labels"
import { advanceTotals, sectionTotals } from "@/lib/proforma"
import { useStore } from "@/lib/store"
import type { DeliveryMode, Invoice, Quote } from "@/lib/types"

/**
 * Transformer une proforma en facture : on choisit la boutique dont le stock est
 * sorti et quand il sort (à l'émission ou par bons de livraison), et on rappelle ce que
 * la facture reprendra (remises, avances).
 */
export function ConvertQuoteDialog({
  quote,
  onOpenChange,
  onDone,
}: {
  quote: Quote | null
  onOpenChange: (open: boolean) => void
  onDone: (invoice: Invoice) => void
}) {
  const convert = useStore((s) => s.convertQuoteToInvoice)
  const stockLevels = useStore((s) => s.stockLevels)
  const { shopOptions, productById } = useLookups(["shopOptions", "productById"])
  const me = useCurrentUser()
  // Choix de l'utilisateur pour cette proforma ; par défaut sa boutique, sinon la première
  const [picked, setPicked] = React.useState<{ quoteId: string; shop?: string; mode?: DeliveryMode } | null>(null)
  const defaultShop = shopOptions.find((s) => s.value === me?.locationId)?.value ?? shopOptions[0]?.value ?? ""
  const mine = picked && picked.quoteId === quote?.id ? picked : null
  const shop = mine?.shop ?? defaultShop
  const mode: DeliveryMode = mine?.mode ?? "immediate"
  const setShop = (v: string) => quote && setPicked({ ...mine, quoteId: quote.id, shop: v })
  const setMode = (v: DeliveryMode) => quote && setPicked({ ...mine, quoteId: quote.id, mode: v })

  if (!quote) return null
  const t = sectionTotals(quote.items)
  const adv = advanceTotals(t.total, quote.advances)
  const products = quote.items.filter((i) => i.productId)
  const short = shop && mode === "immediate" ? stockShortage(quote.items, shop, stockLevels, undefined, (id) => productById.get(id)?.name ?? "Produit") : null

  return (
    <FormDialog
      open={!!quote}
      onOpenChange={onOpenChange}
      title={`Transformer la proforma ${quote.number} en facture`}
      description="La facture reprend toutes les lignes de la proforma, remises comprises."
      submitLabel="Créer la facture"
      onSubmit={async (e) => {
        e.preventDefault()
        if (!shop) return
        const inv = await convert(quote.id, shop, products.length ? mode : "immediate")
        if (inv) onDone(inv)
      }}
    >
      <div className="flex flex-col gap-4 text-sm">
        <div className="flex flex-col gap-1.5">
          <span className="font-medium">Boutique de facturation</span>
          <Select value={shop} onValueChange={setShop}>
            <SelectTrigger className="w-full"><SelectValue placeholder="Choisir la boutique" /></SelectTrigger>
            <SelectContent>
              {shopOptions.map((s) => <SelectItem key={s.value} value={s.value}>{s.label}</SelectItem>)}
            </SelectContent>
          </Select>
          {products.length === 0 && <span className="text-xs text-muted-foreground">Aucun produit du catalogue : le stock n&apos;est pas touché.</span>}
        </div>
        {products.length > 0 && (
          <div className="flex flex-col gap-1.5">
            <span className="font-medium">Livraison des produits</span>
            <Select value={mode} onValueChange={(v) => setMode(v as DeliveryMode)}>
              <SelectTrigger className="w-full"><SelectValue /></SelectTrigger>
              <SelectContent>
                <SelectItem value="immediate">En une fois, à l&apos;émission de la facture</SelectItem>
                <SelectItem value="livraisons">Au fil du chantier, par bons de livraison</SelectItem>
              </SelectContent>
            </Select>
            <span className="text-xs text-muted-foreground">
              {mode === "immediate"
                ? `Les ${products.length} produit(s) du catalogue sortent tout de suite du stock de cette boutique ; les lignes libres (main d'œuvre, prestations) n'y touchent pas.`
                : "Rien ne sort du stock à la création : chaque bon de livraison (depuis la facture) sort les quantités livrées, jusqu'au total facturé."}
            </span>
            {short && (
              <p className="flex items-start gap-2 rounded-md bg-warning/10 p-2 text-xs text-warning">
                <LuTriangleAlert className="mt-0.5 shrink-0" /> Stock insuffisant dans cette boutique : {short}
              </p>
            )}
          </div>
        )}
        <dl className="grid grid-cols-2 gap-x-6 gap-y-1.5 rounded-lg bg-muted/60 p-3">
          {t.remises !== 0 && (
            <>
              <dt className="text-muted-foreground">Total des travaux</dt>
              <dd className="text-right tabular">{formatMoney(t.subtotal)}</dd>
              <dt className="text-muted-foreground">Remises</dt>
              <dd className="text-right text-success tabular">{formatMoney(t.remises)}</dd>
            </>
          )}
          <dt className="font-semibold">Total facturé</dt>
          <dd className="text-right font-semibold tabular">{formatMoney(t.total)}</dd>
          {adv.advances > 0 && (
            <>
              <dt className="text-muted-foreground">Avances déjà versées</dt>
              <dd className="text-right tabular">{formatMoney(-adv.advances)}</dd>
              <dt className="border-t pt-1.5 font-semibold">Reste à payer</dt>
              <dd className="border-t pt-1.5 text-right font-semibold tabular">{formatMoney(adv.net)}</dd>
            </>
          )}
        </dl>
        {adv.advances > 0 && (
          <div className="flex flex-col gap-1">
            <span className="text-xs text-muted-foreground">Avances déjà enregistrées en caisse et en comptabilité à leur réception : elles deviennent des règlements de la facture, sans nouvelle entrée en caisse.</span>
            <ul className="flex flex-col divide-y rounded-lg border text-xs">
              {(quote.advances ?? []).map((a, k) => (
                <li key={k} className="flex justify-between gap-3 px-3 py-1.5">
                  <span>{formatDate(a.date)} · {a.label} · {paymentMethod[a.method ?? "especes"]}</span>
                  <span className="tabular">{formatMoney(a.amount)}</span>
                </li>
              ))}
            </ul>
          </div>
        )}
      </div>
    </FormDialog>
  )
}
