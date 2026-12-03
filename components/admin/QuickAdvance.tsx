"use client";

import { useEffect, useRef, useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import Link from "next/link";
import { ArrowRight, Truck, Check, Undo2, Loader2 } from "lucide-react";
import {
  advanceStatus,
  markOutForDelivery,
  markDelivered,
  markReturned,
} from "@/lib/actions/orders";
import { toMessage, type ActionResult } from "@/lib/action-result";
import { nextStatus, RETURN_REASONS } from "@/lib/status";
import type { StatusCode } from "@/lib/types";

/**
 * Move an order one step along, from the board.
 *
 * The office works a batch a stage at a time — a hundred parcels handed to
 * the courier, then the same hundred marked out for delivery the next
 * morning. Doing that through the order page is three taps and two page
 * loads each; here it is one.
 *
 * What it will not do is guess. Three steps need something the board does
 * not know, and each is asked for rather than assumed:
 *
 *   to Shipped      a courier and a waybill, so this links to the order
 *   to Delivered    whether the rider came back with the cash
 *   to Returned     why it came back
 *
 * Marking an unpaid order delivered without asking about the cash would book
 * money nobody received, which is the one mistake here that reaches the
 * sales figures.
 */
export function QuickAdvance({
  orderId,
  status,
  nextLabel,
  isPaid,
}: {
  orderId: string;
  status: StatusCode;
  /** Label of the stage this order would move to, for the button's face. */
  nextLabel: string | null;
  /** Already paid — so delivering it asks nothing about cash. */
  isPaid: boolean;
}) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [panel, setPanel] = useState<null | "delivered" | "returned">(null);
  const [error, setError] = useState<string | null>(null);
  const wrap = useRef<HTMLDivElement>(null);

  // A panel left open while you scroll the board is just in the way.
  useEffect(() => {
    if (!panel) return;
    const close = (e: PointerEvent) => {
      if (!wrap.current?.contains(e.target as Node)) setPanel(null);
    };
    window.addEventListener("pointerdown", close);
    return () => window.removeEventListener("pointerdown", close);
  }, [panel]);

  function run(fn: () => Promise<ActionResult<unknown>>) {
    setError(null);
    startTransition(async () => {
      try {
        const res = await fn();
        if (!res.ok) {
          setError(res.error);
          return;
        }
        setPanel(null);
        router.refresh();
      } catch (e) {
        // A call that never reached the server — most often a tab opened
        // before the last deploy. toMessage says so in words worth reading.
        setError(toMessage(e));
      }
    });
  }

  const target = nextStatus(status);

  // Nothing to advance to.
  if (!target && status !== "out_for_delivery") return null;

  const btn =
    "inline-flex items-center gap-1 rounded-md border px-2 py-1 text-xs font-medium transition-colors disabled:opacity-50";

  // --- Out with the rider: it either arrived or it came back ---------------
  if (status === "out_for_delivery") {
    return (
      <div ref={wrap} className="relative flex flex-wrap justify-end gap-1">
        <button
          type="button"
          disabled={pending}
          onClick={() =>
            isPaid
              ? run(() => markDelivered(orderId, true))
              : setPanel(panel === "delivered" ? null : "delivered")
          }
          className={`${btn} border-emerald-200 bg-emerald-50 text-emerald-800 hover:bg-emerald-100`}
        >
          {pending ? (
            <Loader2 className="h-3 w-3 animate-spin" />
          ) : (
            <Check className="h-3 w-3" />
          )}
          Delivered
        </button>
        <button
          type="button"
          disabled={pending}
          onClick={() => setPanel(panel === "returned" ? null : "returned")}
          className={`${btn} border-red-200 bg-red-50 text-red-700 hover:bg-red-100`}
        >
          <Undo2 className="h-3 w-3" /> Returned
        </button>

        {panel === "delivered" && (
          <Panel title="Did the rider bring back the cash?">
            <button
              type="button"
              disabled={pending}
              onClick={() => run(() => markDelivered(orderId, true))}
              className={`${btn} w-full justify-center border-emerald-200 bg-emerald-50 text-emerald-800`}
            >
              Yes — COD collected
            </button>
            <button
              type="button"
              disabled={pending}
              onClick={() => run(() => markDelivered(orderId, false))}
              className={`${btn} w-full justify-center border-slate-200 bg-white text-slate-700`}
            >
              No — still unpaid
            </button>
          </Panel>
        )}

        {panel === "returned" && (
          <Panel title="Why did it come back?">
            {RETURN_REASONS.map((r) => (
              <button
                key={r}
                type="button"
                disabled={pending}
                onClick={() => run(() => markReturned(orderId, r))}
                className={`${btn} w-full justify-start border-slate-200 bg-white text-left text-slate-700`}
              >
                {r}
              </button>
            ))}
            <Link
              href={`/orders/${orderId}`}
              className="block pt-0.5 text-[11px] text-[#2a78d6] underline"
            >
              Another reason — open the order
            </Link>
          </Panel>
        )}

        {error && <Err>{error}</Err>}
      </div>
    );
  }

  // --- Shipping needs a courier and a waybill, which the board has not got -
  if (target === "shipped") {
    return (
      <div className="flex justify-end">
        <Link
          href={`/orders/${orderId}`}
          className={`${btn} border-slate-200 bg-white text-slate-700 hover:bg-slate-50`}
        >
          <Truck className="h-3 w-3" /> Ship…
        </Link>
      </div>
    );
  }

  // --- Everything else is a plain step forward ----------------------------
  return (
    <div className="relative flex justify-end">
      <button
        type="button"
        disabled={pending}
        onClick={() =>
          run(() =>
            target === "out_for_delivery"
              ? markOutForDelivery(orderId)
              : advanceStatus(orderId)
          )
        }
        className={`${btn} border-[#2a78d6]/30 bg-[#2a78d6]/10 text-[#1e3a5f] hover:bg-[#2a78d6]/20`}
      >
        {pending ? (
          <Loader2 className="h-3 w-3 animate-spin" />
        ) : (
          <ArrowRight className="h-3 w-3" />
        )}
        {nextLabel ?? "Next"}
      </button>
      {error && <Err>{error}</Err>}
    </div>
  );
}

/** The little sheet a question opens in, anchored to the row's right edge. */
function Panel({
  title,
  children,
}: {
  title: string;
  children: React.ReactNode;
}) {
  return (
    <div className="absolute right-0 top-full z-30 mt-1 w-56 space-y-1 rounded-lg border bg-white p-2 text-left shadow-lg">
      <p className="px-0.5 pb-1 text-[11px] font-medium text-slate-500">
        {title}
      </p>
      {children}
    </div>
  );
}

/** Whatever the server refused, said on the row rather than swallowed. */
function Err({ children }: { children: React.ReactNode }) {
  return (
    <p className="absolute right-0 top-full z-30 mt-1 w-56 rounded-md bg-red-50 p-2 text-left text-[11px] text-red-700 shadow">
      {children}
    </p>
  );
}
