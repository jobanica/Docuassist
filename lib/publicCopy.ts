import { peso } from "./money";
import type { TrackingInfo } from "./tracking";
import { withCourier } from "./status";

/** Replace {token} placeholders; unknown/empty tokens collapse cleanly. */
export function interpolate(
  template: string,
  values: Record<string, string | null | undefined>
): string {
  return template
    .replace(/\{(\w+)\}/g, (_, key: string) => values[key] ?? "")
    // tidy artifacts left when a token was empty (e.g. "via !" / double spaces)
    .replace(/\s{2,}/g, " ")
    .replace(/\s+([.!?,])/g, "$1")
    .trim();
}

function tokens(info: TrackingInfo): Record<string, string> {
  return {
    name: info.first_name ?? "",
    courier: info.courier?.name ?? "",
    number: info.courier?.tracking_number ?? "",
    total: peso(info.total_amount),
    n: String(info.delivery_attempts),
  };
}

/** The main helper line for the current status. */
export function statusHelper(info: TrackingInfo): string {
  if (!info.public_helper) return "";
  return interpolate(info.public_helper, tokens(info));
}

/** Most recent failed-attempt reason from history, if any. */
export function latestFailedReason(info: TrackingInfo): string | null {
  const attempts = info.history.filter((h) => h.event_type === "failed_attempt");
  const last = attempts[attempts.length - 1];
  return last?.note ?? null;
}

export interface AttemptNotice {
  text: string;
  strong: boolean; // attempts >= 2 → prominent RTS warning
}

/**
 * Failed-attempt notice for the public page (§7). Shown while shipped with at
 * least one failed attempt. Escalates at attempts 2–3.
 */
export function attemptNotice(info: TrackingInfo): AttemptNotice | null {
  if (!withCourier(info.status) || info.delivery_attempts <= 0) return null;
  const n = info.delivery_attempts;
  const reason = latestFailedReason(info);
  const total = peso(info.total_amount);
  let text = `Delivery attempt ${n} of 3 was unsuccessful${
    reason ? ` (${reason})` : ""
  }. The courier will try again — please keep your phone reachable and prepare ${total} COD.`;
  const strong = n >= 2;
  if (strong) {
    text += " After 3 failed attempts, your parcel will be returned to sender.";
  }
  return { text, strong };
}

/**
 * Colour for the big status badge on the tracking page.
 *
 * Keyed to the same meaning the rest of the page uses — green for arrived, red
 * for gone wrong, blue for on the move — so a customer glancing at the badge,
 * the stepper and the arrival card is not reading three different stories.
 */
export function statusPillClasses(code: string): string {
  switch (code) {
    case "delivered":
      return "bg-emerald-50 text-emerald-700 ring-emerald-100";
    case "shipped":
      return "bg-blue-50 text-blue-700 ring-blue-100";
    // Nearly there — brighter than shipped, still not the green of arrived.
    case "out_for_delivery":
      return "bg-cyan-50 text-cyan-800 ring-cyan-100";
    case "released":
      return "bg-violet-50 text-violet-700 ring-violet-100";
    case "processing":
      return "bg-amber-50 text-amber-800 ring-amber-100";
    // Waiting on us to ring them — the one stage where the customer has
    // something to do, so it should not look like the passive blue of
    // "received".
    case "for_confirmation":
      return "bg-indigo-50 text-indigo-700 ring-indigo-100";
    case "returned":
    case "blocked":
      return "bg-rose-50 text-rose-700 ring-rose-100";
    case "cancelled":
      return "bg-slate-100 text-slate-600 ring-slate-200";
    default:
      // new_inquiry and details_received: received, nothing to worry about yet.
      return "bg-sky-50 text-sky-700 ring-sky-100";
  }
}

/**
 * The cancellation policy, shown to the customer on their tracking page.
 *
 * A PSA request is paid for and filed the moment it is encoded — the fee is
 * gone whether or not the parcel is accepted — so a cancellation is a straight
 * loss, and the business does not take one. Saying so on the page the customer
 * actually opens is worth more than saying it once in a chat they will scroll
 * past.
 *
 * Kept here rather than inline so the wording is in one findable place; the
 * page decides when it is appropriate to show it.
 */
export const NO_CANCELLATION = {
  heading: "Strictly no cancellation",
  body:
    "Once your request is filed with the PSA it can no longer be cancelled. " +
    "Customers who cancel will not be accommodated for future document requests.",
};
