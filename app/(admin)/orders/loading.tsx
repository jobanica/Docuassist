/**
 * What the board shows while it is being fetched.
 *
 * Without this file the tap does nothing at all until the whole board is
 * ready — on a phone that is several seconds of the previous screen sitting
 * there, which reads as the app having missed the tap, so people tap again.
 * A skeleton costs nothing and answers immediately.
 *
 * Shaped like the real thing — filter bar, then rows — so the page does not
 * jump when the data lands.
 */
export default function Loading() {
  return (
    <div className="animate-pulse space-y-4" aria-busy="true" aria-label="Loading orders">
      {/* Filter bar */}
      <div className="flex flex-wrap items-end gap-3">
        <div className="h-10 min-w-[220px] flex-1 rounded-md bg-slate-200" />
        <div className="h-10 w-28 rounded-md bg-slate-200" />
        <div className="h-10 w-28 rounded-md bg-slate-200" />
        <div className="h-10 w-28 rounded-md bg-slate-200" />
      </div>

      <div className="h-4 w-40 rounded bg-slate-200" />

      {/* Rows: cards on a phone, a table at a desk, same as the board. */}
      <div className="space-y-2.5 md:space-y-0 md:rounded-lg md:border md:bg-card">
        {Array.from({ length: 8 }).map((_, i) => (
          <div
            key={i}
            className="rounded-xl border bg-card p-3 md:rounded-none md:border-0 md:border-b md:p-4 md:last:border-0"
          >
            <div className="h-4 w-1/2 rounded bg-slate-200 md:w-56" />
            <div className="mt-2 h-3 w-1/3 rounded bg-slate-100 md:w-40" />
            <div className="mt-3 flex gap-2">
              <div className="h-5 w-20 rounded-full bg-slate-100" />
              <div className="h-5 w-16 rounded-full bg-slate-100" />
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}
