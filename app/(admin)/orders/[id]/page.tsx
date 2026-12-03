import Link from "next/link";
import { notFound } from "next/navigation";
import { ArrowLeft, ArrowRight, Combine, IdCard, Printer, Send } from "lucide-react";
import { createClient } from "@/lib/supabase/server";
import {
  Card,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { StatusBadge } from "@/components/admin/StatusBadge";
import { StatusStepper } from "@/components/admin/StatusStepper";
import { OrderActions } from "@/components/admin/OrderActions";
import { TrackingPanel } from "@/components/admin/TrackingPanel";
import { PaymentToggle } from "@/components/admin/PaymentToggle";
import { ItemDetails } from "@/components/admin/ItemDetails";
import { DiscountPanel } from "@/components/admin/DiscountPanel";
import { DelayNotice } from "@/components/admin/DelayNotice";
import { SupplierNoteNotice } from "@/components/admin/SupplierNoteNotice";
import { CustomerCard } from "@/components/admin/CustomerCard";
import { DeleteOrder } from "@/components/admin/DeleteOrder";
import { getStaff } from "@/lib/auth";
import { listMessengerPages } from "@/lib/actions/messenger-pages";
import { qrDataUrl, trackingUrl } from "@/lib/qr";
import { peso } from "@/lib/money";
import { idVerificationFee } from "@/lib/actions/settings";
import { verificationCount } from "@/lib/id-verification";
import { supplierNotesForOrder } from "@/lib/actions/supplier";
import { receiptsForOrder } from "@/lib/actions/payments";
import { PaymentVerification } from "@/components/admin/PaymentVerification";
import { fmtDate, fmtDateTime, daysSince } from "@/lib/dates";
import { aging, attemptBadgeClasses, PIPELINE } from "@/lib/status";
import type {
  Courier,
  OrderStatus,
  OrderStatusHistory,
  FormFieldDef,
  StatusCode,
} from "@/lib/types";

export const dynamic = "force-dynamic";

const eventLabel: Record<string, string> = {
  status_change: "",
  failed_attempt: "Failed delivery attempt",
  backward_correction: "Status corrected",
  note: "Note",
};

export default async function OrderDetailPage({
  params,
}: {
  params: { id: string };
}) {
  const supabase = createClient();
  // Deleting is admin-only, so the page has to know who is looking before it
  // can decide whether to offer it.
  const viewer = await getStaff();

  // The staff_users embed names its foreign key: orders points at staff_users
  // twice (who encoded it, who verified its payment), and left ambiguous
  // PostgREST refuses the whole query rather than picking one.
  const { data: order } = await supabase
    .from("orders")
    .select(
      `*,
       customers (*),
       staff_users!orders_payment_verified_by_fkey ( name ),
       couriers ( id, name, tracking_page_url ),
       order_items ( id, service_id, quantity, price_at_order, form_details,
                     pasted_details, name_check_ack_key, name_check_ack_reason,
                     name_check_ack_at, staff_users ( name ),
                     services ( name, code, form_fields ),
                     order_item_files ( id, file_name, mime_type, size_bytes, created_at ) ),
       order_delay_files ( id, file_name, mime_type, size_bytes, created_at )`
    )
    .eq("id", params.id)
    .maybeSingle();

  if (!order) notFound();

  // Opened from an old link or the history: this order's documents live on
  // another one now, so point there rather than showing an empty shell.
  const mergedInto = order.merged_into
    ? (
        await supabase
          .from("orders")
          .select("id, tracking_code")
          .eq("id", order.merged_into)
          .maybeSingle()
      ).data
    : null;

  // What the documents come to before any favour is taken off, including the
  // lookup fee for an ID whose owner cannot find their existing number.
  // total_amount is already net of the discount, so this is the figure the
  // panel counts down from.
  const verifyFee = await idVerificationFee();
  const verifying = verificationCount(order.order_items ?? []);
  // Supplier's own notes on this job — office-only, never on the tracking page.
  const supplierNotes = await supplierNotesForOrder(order.id);
  // Proof the customer attached on the prepaid route, for someone to check.
  const receipts = await receiptsForOrder(order.id);
  const subtotal =
    (order.order_items ?? []).reduce(
      (sum: number, it: any) => sum + Number(it.price_at_order) * it.quantity,
      0
    ) +
    verifying * verifyFee;

  const [
    { data: statuses },
    { data: history },
    { data: couriers },
    messengerPages,
    { data: parsingSetting },
  ] = await Promise.all([
      supabase.from("order_statuses").select("*").order("sort_order"),
      supabase
        .from("order_status_history")
        .select("*, staff_users ( name )")
        .eq("order_id", params.id)
        .order("created_at", { ascending: true }),
      supabase
        .from("couriers")
        .select("*")
        .eq("active", true)
        .order("name"),
      listMessengerPages(),
      supabase
        .from("app_settings")
        .select("value")
        .eq("key", "parsing_enabled")
        .maybeSingle(),
    ]);

  const o = order as any;
  const parsingEnabled = (parsingSetting?.value ?? "true") !== "false";
  const cust = o.customers;
  const statusList = (statuses ?? []) as OrderStatus[];
  const statusLabel =
    statusList.find((s) => s.code === o.status)?.label ?? o.status;
  const age = aging(o.status as StatusCode, o.status_since);
  const publicUrl = trackingUrl(o.tracking_code);
  const qr = await qrDataUrl(publicUrl);

  return (
    <div className="mx-auto max-w-5xl space-y-6">
      <div>
        <div className="flex items-center justify-between gap-3">
          <Link
            href="/orders"
            className="inline-flex items-center gap-1 text-sm text-muted-foreground hover:text-foreground"
          >
            <ArrowLeft className="h-4 w-4" /> Back to orders
          </Link>
          <Link
            href={`/orders/${params.id}/print`}
            className="inline-flex items-center gap-2 rounded-lg bg-[#1e3a5f] px-3 py-2 text-sm font-medium text-white hover:bg-[#17304f]"
          >
            <Printer className="h-4 w-4" /> PSA forms
          </Link>
        </div>
        <div className="mt-2 flex flex-wrap items-center gap-3">
          <h1 className="text-2xl font-semibold">{cust?.full_name}</h1>
          <StatusBadge code={o.status} label={statusLabel} />
          <span className="font-mono text-sm text-muted-foreground">
            {o.tracking_code}
          </span>
          {age === "alert" && (
            <span className="rounded-full bg-red-100 px-2.5 py-0.5 text-xs font-medium text-red-700">
              {daysSince(o.status_since)}d in {statusLabel}
            </span>
          )}
          {o.delivery_attempts > 0 && (
            <span
              className={`rounded-full px-2.5 py-0.5 text-xs font-medium ${attemptBadgeClasses(
                o.delivery_attempts
              )}`}
            >
              Attempt {o.delivery_attempts}/3
            </span>
          )}
        </div>
      </div>

      {o.status === "cancelled" && o.cancel_reason && (
        <Card className="border-destructive/40">
          <CardContent className="py-3 text-sm">
            <span className="font-medium text-destructive">Cancelled:</span>{" "}
            {o.cancel_reason}
          </CardContent>
        </Card>
      )}
      {o.status === "returned" && (
        <Card className={o.reship_requested_at ? "border-emerald-300" : "border-red-300"}>
          <CardContent className="py-3 text-sm">
            <span className="font-medium text-red-700">Returned (RTS):</span>{" "}
            {o.return_reason || "No reason recorded."}
            <span className="mt-1 block text-xs">
              {o.reship_requested_at ? (
                <span className="font-medium text-emerald-800">
                  ✅ Customer requested a reship — press{" "}
                  <strong>Reship</strong> below to send it out again.
                </span>
              ) : (
                <span className="text-muted-foreground">
                  If the customer asks for it again, use <strong>Reship</strong>{" "}
                  below — it goes back out for delivery.
                </span>
              )}
            </span>
          </CardContent>
        </Card>
      )}

      {/* Money first on a prepaid order: nothing should be worked until
          someone has looked at what the customer says they sent. */}
      <PaymentVerification
        orderId={o.id}
        receipts={receipts}
        paid={o.payment_status === "paid"}
        totalAmount={Number(o.total_amount)}
        submittedAt={o.payment_submitted_at ?? null}
        verifiedAt={o.payment_verified_at ?? null}
        verifiedByName={o.staff_users?.name ?? null}
        rejectedReason={o.payment_rejected_reason ?? null}
      />

      <div className="grid gap-6 md:grid-cols-[1fr_1.4fr]">
        {/* Left: pipeline + actions */}
        <div className="space-y-6">
          <Card>
            <CardHeader>
              <CardTitle className="text-base">Pipeline</CardTitle>
            </CardHeader>
            <CardContent className="space-y-4">
              <StatusStepper
                current={o.status}
                statuses={statusList}
                history={(history ?? []) as OrderStatusHistory[]}
              />
              <div className="border-t pt-4">
                <OrderActions
                  orderId={o.id}
                  status={o.status}
                  statuses={statusList}
                  couriers={(couriers ?? []) as Courier[]}
                  deliveryAttempts={o.delivery_attempts}
                  totalAmount={Number(o.total_amount)}
                  reshipRequestedAt={o.reship_requested_at ?? null}
                  // The last live stage it held before the write-off, so the
                  // undo opens on the right answer rather than a guess.
                  //
                  // Keeps only stages that are actually on the pipeline rather
                  // than naming the endings to skip. Excluding just "blocked"
                  // meant a rejected order picked its own write-off row as the
                  // stage to go back to, and the undo then refused it.
                  stageBeforeWriteOff={
                    ((history ?? [])
                      .filter((h: any) =>
                        PIPELINE.includes(h.status as StatusCode)
                      )
                      .at(-1)?.status ?? null) as StatusCode | null
                  }
                />
              </div>
            </CardContent>
          </Card>

          {(o.courier_id || o.status === "delivered") && (
            <Card>
              <CardHeader>
                <CardTitle className="text-base">Shipping &amp; payment</CardTitle>
              </CardHeader>
              <CardContent className="space-y-3 text-sm">
                {o.couriers && (
                  <>
                    <div className="grid grid-cols-2 gap-2">
                      <Info label="Courier" value={o.couriers.name} />
                      <Info
                        label="Tracking #"
                        value={o.courier_tracking_number}
                      />
                      <Info label="Shipped" value={fmtDate(o.shipped_at)} />
                      <Info label="Delivered" value={fmtDate(o.delivered_at)} />
                    </div>
                    {o.couriers.tracking_page_url && (
                      <a
                        href={o.couriers.tracking_page_url}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="inline-block text-xs text-primary hover:underline"
                      >
                        Open {o.couriers.name} tracking page ↗
                      </a>
                    )}
                  </>
                )}
                {o.status === "delivered" && (
                  <div className="border-t pt-3">
                    <PaymentToggle
                      orderId={o.id}
                      paid={o.payment_status === "paid"}
                      totalAmount={Number(o.total_amount)}
                    />
                  </div>
                )}
              </CardContent>
            </Card>
          )}

          <Card>
            <CardHeader>
              <CardTitle className="text-base">Tracking</CardTitle>
            </CardHeader>
            <CardContent>
              <TrackingPanel
                publicUrl={publicUrl}
                qrDataUrl={qr}
                code={o.tracking_code}
                orderId={o.id}
                messengerPages={messengerPages.filter(
                  (p) => p.active || p.id === o.messenger_page_id
                )}
                messengerPageId={o.messenger_page_id ?? null}
              />
            </CardContent>
          </Card>
        </div>

        {/* Right: customer + items + history */}
        <div className="space-y-6">
          <CustomerCard
            customer={cust}
            orderId={o.id}
            parsingEnabled={parsingEnabled}
            parseSource={(() => {
              // Auto-fill reads whichever item actually carries a pasted reply.
              const withPaste = (o.order_items ?? []).find(
                (it: any) => it.pasted_details?.trim()
              );
              return withPaste
                ? { text: withPaste.pasted_details, serviceId: withPaste.service_id }
                : null;
            })()}
          />

          {mergedInto && (
            <div className="rounded-xl border border-[#1e3a5f]/20 bg-[#1e3a5f]/5 p-4">
              <p className="flex items-center gap-2 text-sm font-semibold text-[#1e3a5f]">
                <Combine className="h-4 w-4" />
                Combined into {mergedInto.tracking_code}
              </p>
              <p className="mt-1 text-sm text-[#1e3a5f]/80">
                The documents that were on this order ship in that parcel now.
                This tracking link still works and shows that order, so the
                customer needs nothing from us.
              </p>
              <Link
                href={`/orders/${mergedInto.id}`}
                className="mt-2 inline-flex items-center gap-1.5 rounded-md bg-[#1e3a5f] px-2.5 py-1.5 text-xs font-semibold text-white hover:bg-[#16304f]"
              >
                Open {mergedInto.tracking_code} <ArrowRight className="h-3.5 w-3.5" />
              </Link>
            </div>
          )}

          {/* The supplier has posted the finished ID to the office — a nudge to
              mark Released once it arrives. Only while it is still Processing;
              releasing it clears the flag. */}
          {o.status === "processing" && o.supplier_shipped_at && (
            <div className="rounded-xl border border-violet-200 bg-violet-50 p-4">
              <p className="flex items-center gap-2 text-sm font-semibold text-violet-900">
                <Send className="h-4 w-4" />
                The supplier posted the finished ID
                <span className="font-normal text-violet-700/80">
                  · {fmtDate(o.supplier_shipped_at)}
                </span>
              </p>
              <p className="mt-1 text-sm text-violet-900/90">
                It&apos;s on its way to the office. Mark this order{" "}
                <strong>Released</strong> once the ID is in your hands, then ship
                it to the customer.
              </p>
            </div>
          )}

          {/* What the supplier flagged as missing — above the contents, since
              it is the reason this job is not moving. */}
          <SupplierNoteNotice notes={supplierNotes} />

          {/* A held-up job goes above its own contents: it is the first thing
              to act on when the customer asks where their ID is. */}
          <DelayNotice
            delayedAt={o.delayed_at ?? null}
            reason={o.delay_reason ?? null}
            files={o.order_delay_files ?? []}
          />

          <Card>
            <CardHeader className="flex-row items-center justify-between space-y-0">
              <CardTitle className="text-base">Items</CardTitle>
              <span className="text-sm font-semibold">
                Total: {peso(o.total_amount)}
              </span>
            </CardHeader>
            <CardContent className="space-y-4">
              {o.order_items.map((it: any) => {
                const fields: FormFieldDef[] = it.services?.form_fields ?? [];
                return (
                  <div key={it.id} className="rounded-md border p-3">
                    <div className="mb-2 flex items-center justify-between">
                      <p className="font-medium">
                        {it.services?.name}
                        {it.quantity > 1 && (
                          <span className="text-muted-foreground">
                            {" "}
                            × {it.quantity}
                          </span>
                        )}
                      </p>
                      <span className="text-sm text-muted-foreground">
                        {peso(Number(it.price_at_order) * it.quantity)}
                      </span>
                    </div>
                    <ItemDetails
                      itemId={it.id}
                      orderId={o.id}
                      serviceId={it.service_id}
                      serviceCode={it.services?.code ?? ""}
                      serviceName={it.services?.name ?? "Document"}
                      customerName={o.customers?.full_name ?? "customer"}
                      files={(it.order_item_files ?? []).slice().sort(
                        (a: any, b: any) =>
                          a.created_at < b.created_at ? -1 : 1
                      )}
                      parsingEnabled={parsingEnabled}
                      fields={fields}
                      formDetails={(it.form_details ?? {}) as Record<string, string>}
                      pastedDetails={it.pasted_details ?? null}
                      nameCheck={{
                        key: it.name_check_ack_key ?? null,
                        reason: it.name_check_ack_reason ?? null,
                        at: it.name_check_ack_at ?? null,
                        by: it.staff_users?.name ?? null,
                      }}
                    />
                  </div>
                );
              })}
              {/* The favour done for a regular, kept off the document's own
                  price so the per-service report stays honest. */}
              {/* Its own line, because it is not part of the price of an ID —
                  it is a separate errand at the agency, and the customer was
                  quoted it separately too. */}
              {verifying > 0 && (
                <p className="flex items-center justify-between gap-3 border-t pt-3 text-sm text-violet-700">
                  <span className="inline-flex items-center gap-1.5">
                    <IdCard className="h-3.5 w-3.5" />
                    ID number verification
                    {verifying > 1 && ` × ${verifying}`}
                  </span>
                  <span>{peso(verifying * verifyFee)}</span>
                </p>
              )}

              <DiscountPanel
                orderId={o.id}
                subtotal={subtotal}
                discount={Number(o.discount_amount ?? 0)}
                reason={o.discount_reason ?? null}
                total={Number(o.total_amount)}
                editable={
                  !["delivered", "returned", "cancelled"].includes(o.status)
                }
              />

              {(o.expected_release_date || o.expected_delivery_date) && (
                <div className="grid grid-cols-2 gap-4 border-t pt-3 text-xs">
                  <div>
                    <p className="text-muted-foreground">Expected release</p>
                    <p>{fmtDate(o.expected_release_date)}</p>
                  </div>
                  <div>
                    <p className="text-muted-foreground">Expected delivery</p>
                    <p>{fmtDate(o.expected_delivery_date)}</p>
                  </div>
                </div>
              )}

              {/* The call that licensed the filing. Worth its own line rather
                  than leaving it in the history: if an order is ever disputed,
                  this is the first thing anyone asks for. */}
              {o.confirmed_at && (
                <p className="border-t pt-3 text-xs text-muted-foreground">
                  Confirmed with the customer by phone on{" "}
                  <span className="font-medium text-foreground">
                    {fmtDate(o.confirmed_at)}
                  </span>
                </p>
              )}
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <CardTitle className="text-base">History</CardTitle>
            </CardHeader>
            <CardContent>
              <ol className="space-y-3">
                {(history ?? []).map((h: any) => (
                  <li key={h.id} className="flex gap-3 text-sm">
                    <span className="mt-1 h-2 w-2 shrink-0 rounded-full bg-primary" />
                    <div>
                      <p>
                        {eventLabel[h.event_type]
                          ? `${eventLabel[h.event_type]}`
                          : statusList.find((s) => s.code === h.status)?.label ??
                            h.status}
                        {h.event_type === "failed_attempt" &&
                          h.attempt_number &&
                          ` (${h.attempt_number}/3)`}
                      </p>
                      {h.note && (
                        <p className="text-xs text-muted-foreground">{h.note}</p>
                      )}
                      <p className="text-xs text-muted-foreground">
                        {fmtDateTime(h.created_at)}
                        {h.staff_users?.name && ` · ${h.staff_users.name}`}
                      </p>
                    </div>
                  </li>
                ))}
              </ol>
            </CardContent>
          </Card>
        </div>
      </div>

      {/* Last on the page and apart from everything else: this is not another
          status button, and it should take a deliberate scroll to reach.
          Hidden once an order has shipped or been paid — the action refuses
          those anyway, and offering a button that cannot work is worse than
          not offering it. */}
      {viewer?.role === "admin" &&
        !order.shipped_at &&
        order.payment_status !== "paid" && (
          <DeleteOrder
            orderId={order.id}
            trackingCode={order.tracking_code}
            customerName={order.customers?.full_name ?? "this customer"}
          />
        )}
    </div>
  );
}

function Info({
  label,
  value,
  full,
}: {
  label: string;
  value: string | null | undefined;
  full?: boolean;
}) {
  return (
    <div className={full ? "col-span-2" : ""}>
      <p className="text-muted-foreground">{label}</p>
      <p>{value || "—"}</p>
    </div>
  );
}
