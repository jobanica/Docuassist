import type { StatusCode } from "./types";
import { daysSince } from "./dates";

/** The forward pipeline (excludes terminal cancelled/returned). §4 */
export const PIPELINE: StatusCode[] = [
  "new_inquiry",
  "details_received",
  "call_confirmed",
  "processing",
  "released",
  "shipped",
  "out_for_delivery",
  "delivered",
];

export const TERMINAL: StatusCode[] = [
  "delivered",
  "cancelled",
  "returned",
  "blocked",
  "rejected",
];

/**
 * The stages where the parcel is out of our hands and in the courier's.
 *
 * Everything that can happen to a parcel on the road — a failed attempt, a
 * return, a delivery, a customer asking for a reship — can happen at either
 * of these, so the guards ask this rather than naming one stage. Before this
 * existed they all said `status === "shipped"`, which quietly meant marking an
 * order Out for Delivery would have disabled every button that matters.
 */
export const WITH_COURIER: StatusCode[] = ["shipped", "out_for_delivery"];

/** Is the parcel on the road right now? */
export function withCourier(code: StatusCode): boolean {
  return WITH_COURIER.includes(code);
}

/** Next status in the pipeline, or null if there is none / status is terminal. */
export function nextStatus(code: StatusCode): StatusCode | null {
  const i = PIPELINE.indexOf(code);
  if (i === -1 || i === PIPELINE.length - 1) return null;
  return PIPELINE[i + 1];
}

/** Cancel is allowed from any stage before shipped (and not already terminal). §4 */
export function canCancel(code: StatusCode): boolean {
  const i = PIPELINE.indexOf(code);
  return i !== -1 && i < PIPELINE.indexOf("shipped");
}

export type Aging = "none" | "warn" | "alert";

/**
 * A week with the supplier is worth a look; a fortnight is somebody chasing
 * it. Those two thresholds are the ones the office and the supplier both work
 * to, so they live here and nowhere else — a job the supplier sees as fine and
 * the board shows in red would be worse than no colour at all.
 */
export const PROCESSING_WARN_DAYS = 7;
export const PROCESSING_ALERT_DAYS = 14;

/**
 * A confirmed order ages on a much shorter clock, because nothing is standing
 * in its way.
 *
 * The customer has been rung and has said yes; the only thing between this
 * order and the PSA counter is somebody filing it. A week of that is not a
 * slow job, it is a job nobody picked up — and the customer, who agreed to it
 * on the phone, spends every one of those days wondering whether we took
 * their money and vanished. The default nudge of six days would have shown
 * the board nothing at all for most of that.
 */
export const CONFIRMED_WARN_DAYS = 2;
export const CONFIRMED_ALERT_DAYS = 4;

/**
 * Aging highlight for the orders board. Only active (non-terminal) stages age;
 * `processing` waits on the supplier and `call_confirmed` waits only on
 * somebody filing it, so each has thresholds that match the work — the rest
 * keep a softer nudge.
 */
export function aging(code: StatusCode, statusSince: string): Aging {
  if (TERMINAL.includes(code)) return "none";
  const days = daysSince(statusSince);
  const alertAt =
    code === "processing"
      ? PROCESSING_ALERT_DAYS
      : code === "call_confirmed"
        ? CONFIRMED_ALERT_DAYS
        : 10;
  const warnAt =
    code === "processing"
      ? PROCESSING_WARN_DAYS
      : code === "call_confirmed"
        ? CONFIRMED_WARN_DAYS
        : 6;
  if (days >= alertAt) return "alert";
  if (days >= warnAt) return "warn";
  return "none";
}

/** Tailwind classes for a small ageing pill, for lists that are not the board. */
export const agingPill: Record<Aging, string> = {
  none: "bg-slate-100 text-slate-600",
  warn: "bg-amber-100 text-amber-800",
  alert: "bg-red-100 text-red-700",
};

/** "3 days", "2 weeks" — short enough to sit beside a name. */
export function ageLabel(statusSince: string | null | undefined): string {
  const d = daysSince(statusSince);
  if (d <= 0) return "today";
  if (d === 1) return "1 day";
  if (d < 14) return `${d} days`;
  return `${Math.floor(d / 7)} weeks`;
}

/** Tailwind classes for a status badge, keyed by status code. */
export function statusBadgeClasses(code: StatusCode): string {
  switch (code) {
    case "new_inquiry":
      return "bg-slate-100 text-slate-700";
    case "details_received":
      return "bg-sky-100 text-sky-700";
    // Cleared by the call and ready to file: indigo keeps it clearly apart
    // from the amber of Processing, which is the stage where the money has
    // actually been spent.
    case "call_confirmed":
      return "bg-indigo-100 text-indigo-700";
    case "processing":
      return "bg-amber-100 text-amber-800";
    case "released":
      return "bg-violet-100 text-violet-700";
    case "shipped":
      return "bg-blue-100 text-blue-700";
    // A shade further along than shipped, a shade short of delivered — the
    // board should be able to tell them apart at a glance.
    case "out_for_delivery":
      return "bg-cyan-100 text-cyan-800";
    case "delivered":
      return "bg-emerald-100 text-emerald-700";
    case "cancelled":
      return "bg-gray-200 text-gray-600";
    case "returned":
      return "bg-red-100 text-red-700";
    // Lost like a return, but for a different reason — a different red so the
    // board can tell "the parcel came back" from "we lost the customer".
    case "blocked":
      return "bg-rose-200 text-rose-900";
    // The third way a sale dies. Orange rather than another red, because the
    // one thing the board must never do is make a refusal look like a courier
    // failure — they are read off the same screen and chased differently.
    case "rejected":
      return "bg-orange-100 text-orange-800";
    default:
      return "bg-slate-100 text-slate-700";
  }
}

/** Badge styling for delivery attempts: 1/3 neutral, 2/3 amber, 3/3 red. §4 */
export function attemptBadgeClasses(attempts: number): string {
  if (attempts >= 3) return "bg-red-100 text-red-700";
  if (attempts === 2) return "bg-amber-100 text-amber-800";
  return "bg-slate-100 text-slate-700";
}

/**
 * Why an order was written off as unreachable.
 *
 * Offered as a list rather than a free-text box so the losses can be counted
 * by cause later — "blocked us" and "number no longer working" are different
 * problems, and only one of them is about the customer changing their mind.
 */
export const BLOCKED_REASONS = [
  "Blocked us on Messenger",
  "Not replying / seen-zoned",
  "Mobile number unreachable",
  "Refused the order after processing",
  "Wrong or fake contact details",
];

/**
 * Why the customer refused the parcel at the door.
 *
 * A list rather than free text for the same reason as the write-off reasons
 * above: "no cash on hand" and "changed their mind" are different problems,
 * and only one of them is fixed by ringing ahead before the rider sets off.
 */
export const REJECTED_REASONS = [
  "Refused at the door",
  "No cash for the COD",
  "Changed their mind",
  "Says they did not order it",
  "Not the person who ordered",
];

/**
 * Why a parcel came back.
 *
 * Offered as a list for the same reason as the write-off reasons above: a
 * return that happened because nobody was home is a different problem from
 * one where the address was wrong, and only a list makes them countable.
 * The board's quick action uses these; the order page still takes free text
 * for anything that does not fit.
 */
export const RETURN_REASONS = [
  "3 failed attempts",
  "Customer unreachable",
  "Refused by customer",
  "Wrong or incomplete address",
  "Customer had no cash for COD",
];

/** Common failed-delivery reasons offered to staff (§4). */
export const FAILED_ATTEMPT_REASONS = [
  "No one home",
  "Wrong address",
  "Refused / cancelled by customer",
  "Customer unreachable",
  "No cash for COD",
  "Rescheduled by customer",
];
