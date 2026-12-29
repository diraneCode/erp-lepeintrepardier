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
import type { Invoice, Quote } from "@/lib/types"

/**
 * Transformer une proforma en facture : on choisit la boutique dont le stock est
 * sorti, et on rappelle ce que la facture reprendra (remises, avances).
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
  const [picked, setPicked] = React.useState<{ quoteId: string; shop: string } | null>(null)
  const defaultShop = shopOptions.find((s) => s.value === me?.locationId)?.value ?? shopOptions[0]?.value ?? ""
  const shop = picked && picked.quoteId === quote?.id ? picked.shop : defaultShop
  const setShop = (v: string) => quote && setPicked({ quoteId: quote.id, shop: v })

  if (!quote) return null
  const t = sectionTotals(quote.items)
  const adv = advanceTotals(t.total, quote.advances)
  const products = quote.items.filter((i) => i.productId)
  const short = shop ? stockShortage(quote.items, shop, stockLevels, undefined, (id) => productById.get(id)?.name ?? "Produit") : null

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
        const inv = await convert(quote.id, shop)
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
          <span className="text-xs text-muted-foreground">
            {products.length
              ? `Les ${products.length} produit(s) du catalogue sortent du stock de cette boutique ; les lignes libres (main d'œuvre, prestations) n'y touchent pas.`
              : "Aucun produit du catalogue : le stock n'est pas touché."}
          </span>
          {short && (
            <p className="flex items-start gap-2 rounded-md bg-warning/10 p-2 text-xs text-warning">
              <LuTriangleAlert className="mt-0.5 shrink-0" /> Stock insuffisant dans cette boutique : {short}
            </p>
          )}
        </div>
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
            <span className="text-xs text-muted-foreground">Chaque avance devient un encaissement de la facture (caisse et comptabilité à sa date) :</span>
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
