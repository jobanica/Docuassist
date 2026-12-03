import Link from "next/link";
import { Plus, Lock } from "lucide-react";
import { getStaff } from "@/lib/auth";
import { createClient } from "@/lib/supabase/server";
import { buttonVariants } from "@/components/ui/button";
import { OrdersTable, type OrderRow } from "@/components/admin/OrdersTable";
import { fetchAll } from "@/lib/supabase/fetch-all";
import { surnameIssues, nameCheckAccepted } from "@/lib/parse/surname";
import {
  documentOwnerNames,
  documentSearchText,
  sameParty,
} from "@/lib/order-people";
import type { OrderStatus, Service } from "@/lib/types";
import { listTags } from "@/lib/actions/tags";
import { shippingFee } from "@/lib/actions/settings";
import { TERMINAL } from "@/lib/status";

export const dynamic = "force-dynamic";

/**
 * How long a finished order stays on the board by default.
 *
 * Everything still moving is always loaded. Finished work — delivered,
 * cancelled, returned, blocked, refused — is only worth having in front of
 * you for as long as someone might still ask about it; past that it is
 * history, and history is what `?all=1` is for.
 */
const FINISHED_WINDOW_DAYS = 30;

export default async function OrdersPage({
  searchParams,
}: {
  searchParams: { all?: string };
}) {
  const supabase = createClient();
  // The board holds every row it shows so that search, the filters and the
  // tags all work without a round trip. That is the right trade until the
  // table gets long: at fifteen hundred orders it was over a megabyte, and
  // on a phone a megabyte is several seconds before anything appears. Two
  // thirds of it was finished work nobody was looking at.
  const showAll = searchParams.all === "1";
  const since = new Date(
    Date.now() - FINISHED_WINDOW_DAYS * 86_400_000
  ).toISOString();
  // Still moving, or finished recently enough to still be asked about.
  const inScope = `status.not.in.(${TERMINAL.join(",")}),status_since.gte.${since}`;

  const [
    staff,
    { data: statuses },
    { data: services },
    { data: orders, error: ordersError },
    { data: attempts },
    tags,
    fee,
    { count: olderCount },
  ] =
    await Promise.all([
      getStaff(),
      supabase.from("order_statuses").select("*").order("sort_order"),
      supabase.from("services").select("*").order("sort_order").order("name"),
      // The staff_users embed names its foreign key: orders points at
      // staff_users twice (who encoded the order, and who verified its
      // payment), and left ambiguous PostgREST refuses the whole query —
      // which the page would quietly render as an empty board.
      // Paged, because PostgREST caps a single response at 1000 rows and says
      // nothing about the rest: past a thousand orders the board silently
      // stopped at its oldest 34 and reported "1000 of 1000".
      fetchAll<any>((from, to) =>
        supabase
          .from("orders")
          .select(
            `id, tracking_code, status, total_amount, discount_amount, created_at, status_since,
             delayed_at, delay_reason, supplier_shipped_at, reship_count, reship_requested_at,
             payment_status, payment_submitted_at,
             courier_tracking_number,
             delivery_attempts, source, created_by,
             customers ( id, full_name, phone, customer_tags ( tag_id ) ),
             staff_users!orders_created_by_fkey ( name ),
             supplier_notes ( id, addressed_at ),
             order_items ( form_details, quantity, name_check_ack_key,
                           services ( code, name ) )`,
            { count: "exact" }
          )
          // An order combined into another has no documents and no money left
          // on it — the board would just be showing the same job twice.
          .is("merged_into", null)
          .or(showAll ? "id.not.is.null" : inScope)
          .order("created_at", { ascending: false })
          // The id breaks ties. Two orders encoded in the same instant — a
          // bulk import will do it — could otherwise land in a different
          // arrangement per page, repeating one and losing another.
          .order("id")
          .range(from, to)
      ),
      // Why each delivery failed, for the call list. Oldest first so the loop
      // below leaves the most recent attempt per order in the map.
      // Well under the cap today, but it grows with every failed delivery and
      // would truncate from the far end without a word.
      fetchAll<any>((from, to) =>
        supabase
          .from("order_status_history")
          .select("order_id, note, attempt_number, created_at", {
            count: "exact",
          })
          .eq("event_type", "failed_attempt")
          .order("created_at", { ascending: true })
          .order("id")
          .range(from, to)
      ),
      listTags(),
      shippingFee(),
      // How much history the default view is leaving out. Counted rather than
      // fetched — head:true sends no rows, only the number.
      showAll
        ? Promise.resolve({ count: 0 })
        : supabase
            .from("orders")
            .select("id", { count: "exact", head: true })
            .is("merged_into", null)
            .in("status", TERMINAL)
            .lt("status_since", since),
    ]);

  // A failed query and a genuinely empty board both arrive here as no rows.
  // Left unsaid, the second reading is the one staff take — and "all our
  // orders are gone" is a far more alarming thing to be wrong about than a
  // warning they can act on, so the failure says so out loud.
  if (ordersError) console.error("orders board query failed", ordersError);

  const statusLabel = new Map(
    (statuses ?? []).map((s) => [s.code, s.label as string])
  );

  const lastAttempt = new Map<string, { note: string | null; at: string }>();
  for (const a of attempts ?? []) {
    lastAttempt.set(a.order_id, { note: a.note, at: a.created_at });
  }

  const rows: OrderRow[] = (orders ?? []).map((o: any) => {
    const svcCodes: string[] = [];
    const svcNames: string[] = [];
    // The parents'-surname rule is checked here rather than only inside the
    // order, so the ones to go back over can be found from the board instead
    // of by opening every order to look. One staff has accepted — unmarried
    // parents, adoption — drops off the list: it has been looked at, and the
    // list is for the ones that haven't.
    const nameIssues: string[] = [];
    // The people named on the documents — so an order booked under one customer
    // is still found and shown by whoever each certificate is actually for.
    const ownerNames: string[] = [];
    const searchNames: string[] = [];
    let documents = 0;
    for (const it of o.order_items ?? []) {
      documents += it.quantity ?? 1;
      const details = (it.form_details ?? {}) as Record<string, string>;
      ownerNames.push(...documentOwnerNames(details));
      const st = documentSearchText(details);
      if (st) searchNames.push(st);
      if (it.services) {
        svcCodes.push(it.services.code);
        svcNames.push(it.services.name);
        if (nameCheckAccepted(details, it.name_check_ack_key)) continue;
        for (const issue of surnameIssues(it.services.code, details)) {
          nameIssues.push(issue.message);
        }
      }
    }
    return {
      id: o.id,
      tracking_code: o.tracking_code,
      courier_tracking_number: o.courier_tracking_number ?? null,
      status: o.status,
      status_label: statusLabel.get(o.status) ?? o.status,
      total_amount: Number(o.total_amount),
      discount_amount: Number(o.discount_amount ?? 0),
      document_count: documents,
      created_at: o.created_at,
      status_since: o.status_since,
      delayed_at: o.delayed_at ?? null,
      delay_reason: o.delay_reason ?? null,
      // The supplier has posted the finished ID and it is on its way to the
      // office — a nudge to release once it lands.
      id_posted:
        o.status === "processing" && Boolean(o.supplier_shipped_at),
      // Times this order has been sent back out after a return — the board
      // filters and badges on it so a reship can be found again later.
      reship_count: Number(o.reship_count ?? 0),
      // The customer has asked for a reship that hasn't happened yet — the
      // actionable ones to watch for when the returned parcel arrives.
      reship_requested: Boolean(o.reship_requested_at),
      // Paid online and waiting for someone to check the receipt. Nothing
      // should be filed until this clears, so it is a queue, not a badge.
      payment_to_verify:
        Boolean(o.payment_submitted_at) && o.payment_status !== "paid",
      is_paid: o.payment_status === "paid",
      // Any supplier note nobody has marked handled — the board flags it so
      // the TIN/PhilHealth staff can find the ones still waiting on them.
      open_supplier_notes: (o.supplier_notes ?? []).filter(
        (n: any) => !n.addressed_at
      ).length,
      delivery_attempts: o.delivery_attempts,
      source: o.source ?? "staff",
      customer_id: o.customers?.id ?? null,
      customer_name: o.customers?.full_name ?? "—",
      customer_phone: o.customers?.phone ?? null,
      tag_ids: (o.customers?.customer_tags ?? []).map((t: any) => t.tag_id),
      created_by_id: o.created_by ?? null,
      created_by_name: o.staff_users?.name ?? null,
      service_codes: svcCodes,
      service_names: svcNames,
      // Distinct owner names, minus one that just repeats the customer — the
      // board only needs to point out the ones that differ.
      document_owners: Array.from(
        new Set(ownerNames.map((n) => n.trim()).filter(Boolean))
      ).filter((n) => !sameParty(n, o.customers?.full_name ?? "")),
      document_search: searchNames.join(" "),
      name_issues: nameIssues,
      last_attempt_note: lastAttempt.get(o.id)?.note ?? null,
      last_attempt_at: lastAttempt.get(o.id)?.at ?? null,
    };
  });

  return (
    <div className="space-y-6">
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-semibold">Orders</h1>
          <p className="text-sm text-muted-foreground">
            Filter, search, and track every order through the pipeline.
          </p>
          {staff && staff.service_ids.length > 0 && (
            <p className="mt-2 inline-flex items-center gap-1.5 rounded-md bg-amber-50 px-2.5 py-1 text-xs text-amber-900">
              <Lock className="h-3.5 w-3.5" />
              Showing only{" "}
              {(services ?? [])
                .filter((s) => staff.service_ids.includes(s.id))
                .map((s) => s.name)
                .join(", ")}{" "}
              — the documents your account covers.
            </p>
          )}
        </div>
        <Link href="/orders/new" className={buttonVariants()}>
          <Plus className="h-4 w-4" /> New order
        </Link>
      </div>

      {ordersError && (
        <div className="rounded-md border border-red-300 bg-red-50 p-4 text-sm text-red-800">
          <p className="font-semibold">Couldn&apos;t load the orders list.</p>
          <p className="mt-1">
            Nothing has been lost — this page failed to read them. Refresh, and
            if it keeps happening send this to your developer:{" "}
            <code className="rounded bg-red-100 px-1">{ordersError.message}</code>
          </p>
        </div>
      )}

      <OrdersTable
        tags={tags}
        shippingFee={fee}
        orders={rows}
        showingAll={showAll}
        olderCount={olderCount ?? 0}
        finishedWindowDays={FINISHED_WINDOW_DAYS}
        statuses={(statuses ?? []) as OrderStatus[]}
        services={
          staff && staff.service_ids.length > 0
            ? ((services ?? []) as Service[]).filter((s) =>
                staff.service_ids.includes(s.id)
              )
            : ((services ?? []) as Service[])
        }
      />
    </div>
  );
}
