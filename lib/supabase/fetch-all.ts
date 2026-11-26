/**
 * Read every row a query matches, instead of just the first page.
 *
 * PostgREST returns at most `max-rows` rows — 1000 on Supabase — however many
 * actually match, and says nothing about the ones it left behind. A page built
 * on a single select therefore stops growing at a thousand and still looks
 * complete: the orders board read "1000 of 1000 orders" while the 34 oldest
 * jobs had quietly fallen off the end of it. Nothing errors, nothing warns,
 * and the number even looks reassuringly round.
 *
 * So: walk the pages until we hold everything the server counted.
 *
 * Callers must ask for `{ count: "exact" }` and must sort on something unique
 * (append the id to the sort). Without a stable order the database is free to
 * return rows in a different arrangement per page, which quietly duplicates
 * some and drops others across a page boundary.
 */
export async function fetchAll<T>(
  page: (
    from: number,
    to: number
  ) => PromiseLike<{
    data: T[] | null;
    error: { message: string } | null;
    count?: number | null;
  }>,
  pageSize = 1000
): Promise<{ data: T[]; error: { message: string } | null }> {
  const rows: T[] = [];

  // First page on its own: its count says how much is left, and the number of
  // rows it actually returned is the real page size — a server whose cap is
  // below the one asked for would otherwise have its later offsets computed
  // from a stride it never used, striding over the rows it had no room for.
  const first = await page(0, pageSize - 1);
  if (first.error) return { data: rows, error: first.error };
  const head = first.data ?? [];
  rows.push(...head);

  const total = first.count ?? null;
  const stride = head.length || pageSize;
  // Nothing more to ask for: the server counted no more than we hold, or it
  // gave a short page and never told us a total.
  if (head.length === 0) return { data: rows, error: null };
  if (total === null ? head.length < pageSize : rows.length >= total) {
    return { data: rows, error: null };
  }

  if (total !== null) {
    // The rest at once rather than one after another. The board waits on the
    // slowest of them instead of the sum, which on a round trip to another
    // continent is the difference a person actually feels.
    const offsets: number[] = [];
    for (let from = stride; from < total; from += stride) offsets.push(from);
    const pages = await Promise.all(
      offsets.map((from) => page(from, from + stride - 1))
    );
    for (const r of pages) {
      if (r.error) return { data: rows, error: r.error };
      rows.push(...(r.data ?? []));
    }
    return { data: rows, error: null };
  }

  // No count to plan with, so walk it a page at a time until one comes back
  // short. An empty page stops the walk whatever the count claims, so a
  // disagreement cannot spin this against the database.
  for (let from = stride; ; from += stride) {
    const { data, error } = await page(from, from + stride - 1);
    if (error) return { data: rows, error };
    const batch = data ?? [];
    rows.push(...batch);
    if (batch.length < stride) break;
  }

  return { data: rows, error: null };
}
