/** The dashboard runs six reporting queries before it can draw anything, so
 *  it is the slowest page in the office and the one most worth answering
 *  straight away. */
export default function Loading() {
  return (
    <div className="animate-pulse space-y-6" aria-busy="true" aria-label="Loading dashboard">
      <div className="h-8 w-48 rounded bg-slate-200" />
      <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
        {Array.from({ length: 4 }).map((_, i) => (
          <div key={i} className="h-28 rounded-2xl bg-white p-5 shadow-sm">
            <div className="h-3 w-20 rounded bg-slate-200" />
            <div className="mt-4 h-6 w-28 rounded bg-slate-200" />
          </div>
        ))}
      </div>
      <div className="grid gap-4 lg:grid-cols-3">
        <div className="h-64 rounded-2xl bg-white shadow-sm lg:col-span-2" />
        <div className="h-64 rounded-2xl bg-white shadow-sm" />
      </div>
      <div className="h-80 rounded-2xl bg-white shadow-sm" />
    </div>
  );
}
