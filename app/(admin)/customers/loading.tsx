/** Same reason as the orders board: the list is long enough that a tap with
 *  no answer reads as a missed tap. */
export default function Loading() {
  return (
    <div className="animate-pulse space-y-4" aria-busy="true" aria-label="Loading customers">
      <div className="h-10 w-full max-w-sm rounded-md bg-slate-200" />
      <div className="h-4 w-40 rounded bg-slate-200" />
      <div className="space-y-2.5 md:space-y-0 md:rounded-lg md:border md:bg-card">
        {Array.from({ length: 8 }).map((_, i) => (
          <div
            key={i}
            className="rounded-xl border bg-card p-3 md:rounded-none md:border-0 md:border-b md:p-4 md:last:border-0"
          >
            <div className="h-4 w-2/5 rounded bg-slate-200 md:w-52" />
            <div className="mt-2 h-3 w-1/4 rounded bg-slate-100 md:w-32" />
          </div>
        ))}
      </div>
    </div>
  );
}
