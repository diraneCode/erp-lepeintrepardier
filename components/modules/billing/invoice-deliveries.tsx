"use client"

import * as React from "react"
import { toast } from "sonner"
import { LuFileDown, LuTrash2, LuTruck } from "react-icons/lu"

import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { Textarea } from "@/components/ui/textarea"
import { ConfirmDialog } from "@/components/shared/confirm-dialog"
import { FormDialog } from "@/components/shared/form-dialog"
import { toDocumentClient } from "@/components/modules/commercial/document-lines"
import { useLookups } from "@/hooks/use-lookups"
import { exportDeliveryNotePDF } from "@/lib/export"
import { formatDate, formatNumber, toISODate } from "@/lib/format"
import { useCollection, useStore } from "@/lib/store"
import type { DeliveryNote, Invoice } from "@/lib/types"

type Line = { productId: string; description: string; ordered: number; delivered: number; remaining: number }

/** Quantités par produit (lignes libres exclues : elles ne se livrent pas depuis le stock) */
function sumByProduct(items: { productId?: string; quantity: number }[]) {
  const m = new Map<string, number>()
  items.forEach((i) => i.productId && m.set(i.productId, (m.get(i.productId) ?? 0) + i.quantity))
  return m
}

/** Facturé, livré et reste à livrer par produit, compte tenu des bons donnés */
function deliveryLines(invoice: Invoice, notes: DeliveryNote[], name: (id: string) => string): Line[] {
  const ordered = sumByProduct(invoice.items)
  const delivered = sumByProduct(notes.flatMap((n) => n.items))
  return [...ordered.entries()].map(([productId, qty]) => {
    const done = delivered.get(productId) ?? 0
    return { productId, description: invoice.items.find((i) => i.productId === productId)?.description || name(productId), ordered: qty, delivered: done, remaining: Math.max(0, qty - done) }
  })
}

/**
 * Livraisons d'une facture « livraisons » (chantier) : reste à livrer par produit,
 * bons de livraison donnés (PDF, suppression) et saisie d'un nouveau bon.
 */
export function InvoiceDeliveries({ invoice, canWrite }: { invoice: Invoice; canWrite: boolean }) {
  const all = useCollection("deliveryNotes")
  const deleteDelivery = useStore((s) => s.deleteDelivery)
  const { productById, clientById, shopName } = useLookups(["productById", "clientById", "shopName"])
  const name = React.useCallback((id: string) => productById.get(id)?.name ?? "Produit", [productById])
  const notes = React.useMemo(() => all.filter((n) => n.invoiceId === invoice.id).sort((a, b) => a.date.localeCompare(b.date) || a.number.localeCompare(b.number)), [all, invoice.id])
  const lines = React.useMemo(() => deliveryLines(invoice, notes, name), [invoice, notes, name])
  const left = lines.reduce((s, l) => s + l.remaining, 0)
  const open = invoice.status !== "brouillon" && invoice.status !== "annulee"

  const [creating, setCreating] = React.useState(false)
  const [toDelete, setToDelete] = React.useState<DeliveryNote | null>(null)

  const pdf = (n: DeliveryNote) => {
    // « Déjà livré » : les bons antérieurs à celui-ci
    const before = notes.slice(0, notes.indexOf(n))
    const prev = sumByProduct(before.flatMap((b) => b.items))
    const ordered = sumByProduct(invoice.items)
    return exportDeliveryNotePDF({
      number: n.number,
      date: n.date,
      invoiceNumber: invoice.number,
      client: toDocumentClient(clientById.get(invoice.clientId)),
      issuer: shopName(n.locationId),
      receivedBy: n.receivedBy,
      note: n.note,
      lines: n.items.map((i) => {
        const o = ordered.get(i.productId) ?? 0
        const b = prev.get(i.productId) ?? 0
        return { description: lines.find((l) => l.productId === i.productId)?.description ?? name(i.productId), ordered: o, before: b, delivered: i.quantity, remaining: Math.max(0, o - b - i.quantity) }
      }),
    }).then(() => toast.success("Bon de livraison PDF généré", { description: n.number }))
  }

  return (
    <div className="flex flex-col gap-3">
      <div className="overflow-x-auto rounded-lg border">
        <table className="w-full text-sm">
          <thead className="bg-muted/60 text-xs text-muted-foreground">
            <tr>
              <th className="px-3 py-2 text-left font-medium">Produit</th>
              <th className="px-3 py-2 text-right font-medium">Facturé</th>
              <th className="px-3 py-2 text-right font-medium">Livré</th>
              <th className="px-3 py-2 text-right font-medium">Reste</th>
            </tr>
          </thead>
          <tbody className="divide-y">
            {lines.map((l) => (
              <tr key={l.productId}>
                <td className="px-3 py-2">{l.description}</td>
                <td className="px-3 py-2 text-right tabular">{formatNumber(l.ordered)}</td>
                <td className="px-3 py-2 text-right tabular">{formatNumber(l.delivered)}</td>
                <td className={l.remaining ? "px-3 py-2 text-right font-medium text-warning tabular" : "px-3 py-2 text-right text-success tabular"}>{l.remaining ? formatNumber(l.remaining) : "Livré"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {notes.length > 0 && (
        <div className="flex flex-col divide-y rounded-lg border">
          {notes.map((n) => (
            <div key={n.id} className="flex items-center justify-between gap-3 px-3 py-2 text-sm">
              <div className="min-w-0">
                <div className="font-medium">{n.number}</div>
                <div className="truncate text-xs text-muted-foreground">
                  {formatDate(n.date)} · {n.items.map((i) => `${formatNumber(i.quantity)} × ${lines.find((l) => l.productId === i.productId)?.description ?? name(i.productId)}`).join(", ")}
                  {n.receivedBy ? ` · reçu par ${n.receivedBy}` : ""}
                </div>
              </div>
              <div className="flex shrink-0 gap-1">
                <Button variant="ghost" size="icon" onClick={() => pdf(n)} aria-label={`PDF du bon ${n.number}`}>
                  <LuFileDown />
                </Button>
                {canWrite && (
                  <Button variant="ghost" size="icon" className="text-muted-foreground hover:text-destructive" onClick={() => setToDelete(n)} aria-label={`Supprimer le bon ${n.number}`}>
                    <LuTrash2 />
                  </Button>
                )}
              </div>
            </div>
          ))}
        </div>
      )}

      {canWrite && open && left > 0 && (
        <Button variant="outline" size="sm" className="self-start" onClick={() => setCreating(true)}>
          <LuTruck /> Nouveau bon de livraison
        </Button>
      )}
      {invoice.status === "brouillon" && <p className="text-xs text-muted-foreground">Émettez la facture pour enregistrer ses livraisons.</p>}

      {creating && <NewDeliveryDialog invoice={invoice} lines={lines} onClose={() => setCreating(false)} />}
      <ConfirmDialog
        open={!!toDelete}
        onOpenChange={(o) => !o && setToDelete(null)}
        title={`Supprimer le bon ${toDelete?.number ?? ""} ?`}
        description="Les quantités de ce bon reviennent dans le stock de la boutique et redeviennent à livrer."
        confirmLabel="Supprimer"
        destructive
        onConfirm={async () => {
          if (!toDelete) return
          if (await deleteDelivery(toDelete.id)) toast.success("Bon de livraison supprimé", { description: toDelete.number })
          setToDelete(null)
        }}
      />
    </div>
  )
}

function NewDeliveryDialog({ invoice, lines, onClose }: { invoice: Invoice; lines: Line[]; onClose: () => void }) {
  const createDelivery = useStore((s) => s.createDelivery)
  const stockLevels = useStore((s) => s.stockLevels)
  const today = toISODate(new Date())
  const [date, setDate] = React.useState(today < invoice.date ? invoice.date : today)
  const [receivedBy, setReceivedBy] = React.useState("")
  const [note, setNote] = React.useState("")
  // Par défaut : tout le reste à livrer
  const [qty, setQty] = React.useState<Record<string, string>>(() => Object.fromEntries(lines.map((l) => [l.productId, l.remaining ? String(l.remaining) : ""])))
  const [error, setError] = React.useState<string | null>(null)
  const stockOf = (id: string) => stockLevels.find((s) => s.productId === id && s.locationId === invoice.boutiqueId)?.quantity ?? 0

  return (
    <FormDialog
      open
      onOpenChange={(o) => !o && onClose()}
      title={`Livraison — facture ${invoice.number}`}
      description="Les quantités livrées sortent du stock de la boutique de la facture, à la date du bon."
      submitLabel="Enregistrer le bon"
      size="lg"
      onSubmit={async (e) => {
        e.preventDefault()
        const items = lines.map((l) => ({ productId: l.productId, quantity: Number(qty[l.productId] || 0) })).filter((i) => i.quantity > 0)
        const over = lines.find((l) => Number(qty[l.productId] || 0) > l.remaining)
        if (!items.length) return setError("Indiquez au moins une quantité à livrer.")
        if (items.some((i) => !Number.isInteger(i.quantity))) return setError("Les quantités livrées sont des nombres entiers.")
        if (over) return setError(`${over.description} : reste ${formatNumber(over.remaining)} à livrer.`)
        if (date < invoice.date) return setError(`La livraison ne peut pas précéder la facture (${formatDate(invoice.date)}).`)
        setError(null)
        const note_ = await createDelivery({ invoiceId: invoice.id, date, items, receivedBy: receivedBy.trim() || undefined, note: note.trim() || undefined })
        if (!note_) return
        toast.success("Bon de livraison enregistré", { description: note_.number })
        onClose()
      }}
    >
      <div className="flex flex-col gap-4 text-sm">
        <div className="grid gap-3 sm:grid-cols-2">
          <div className="flex flex-col gap-1.5">
            <Label htmlFor="bl-date">Date de livraison</Label>
            <Input id="bl-date" type="date" value={date} min={invoice.date} onChange={(e) => setDate(e.target.value)} required />
          </div>
          <div className="flex flex-col gap-1.5">
            <Label htmlFor="bl-recv">Reçu par</Label>
            <Input id="bl-recv" value={receivedBy} onChange={(e) => setReceivedBy(e.target.value)} placeholder="Ex : chef de chantier" />
          </div>
        </div>
        <div className="overflow-x-auto rounded-lg border">
          <table className="w-full text-sm">
            <thead className="bg-muted/60 text-xs text-muted-foreground">
              <tr>
                <th className="px-3 py-2 text-left font-medium">Produit</th>
                <th className="px-3 py-2 text-right font-medium">Reste</th>
                <th className="px-3 py-2 text-right font-medium">En stock</th>
                <th className="w-32 px-3 py-2 text-right font-medium">À livrer</th>
              </tr>
            </thead>
            <tbody className="divide-y">
              {lines.map((l) => {
                const want = Number(qty[l.productId] || 0)
                const short = want > stockOf(l.productId)
                return (
                  <tr key={l.productId}>
                    <td className="px-3 py-2">{l.description}</td>
                    <td className="px-3 py-2 text-right tabular">{formatNumber(l.remaining)}</td>
                    <td className={short ? "px-3 py-2 text-right text-destructive tabular" : "px-3 py-2 text-right tabular"}>{formatNumber(stockOf(l.productId))}</td>
                    <td className="px-3 py-1.5">
                      <Input
                        type="number"
                        min={0}
                        max={l.remaining}
                        step={1}
                        disabled={!l.remaining}
                        aria-label={`Quantité livrée — ${l.description}`}
                        className="text-right tabular"
                        value={qty[l.productId] ?? ""}
                        onChange={(e) => setQty((q) => ({ ...q, [l.productId]: e.target.value }))}
                      />
                    </td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </div>
        <div className="flex flex-col gap-1.5">
          <Label htmlFor="bl-note">Observations</Label>
          <Textarea id="bl-note" rows={2} value={note} onChange={(e) => setNote(e.target.value)} placeholder="Lieu de livraison, état de la marchandise…" />
        </div>
        {error && <p className="text-sm text-destructive">{error}</p>}
      </div>
    </FormDialog>
  )
}
