# SQL 4: Indexing & Query Plans (`EXPLAIN ANALYZE`)

> **Level:** SDE-II · **Prereqs:** [NULLs, COALESCE & Subqueries](03-nulls-coalesce-subqueries-and-ctes.md) · **Master Script:** [master-script.sql](master-script.sql)

## TL;DR

- **Every index speeds up `SELECT` and slows down `INSERT`/`UPDATE`/`DELETE`** (the DB must update every B-tree on writes).
- **Composite index order rule:** **Equality (`=`) columns first, Range (`>`, `<`, `BETWEEN`) columns last** — and queries only use a B-tree efficiently from the **leftmost** column onward.
- **Covering index (`INCLUDE`):** Stores extra columns in B-tree leaf pages so Postgres answers via **Index Only Scan** without touching the table heap.
- **Partial index (`WHERE ...`):** Indexes only the hot slice of rows (e.g. `WHERE deleted_at IS NULL` or `WHERE status = 'failing'`) — tiny index, fast writes.

---

## 1. B-Tree Composite Index: Leftmost Prefix & Equality-Before-Range

Suppose you create:
```sql
CREATE INDEX idx_checks_org_policy_time
    ON control_checks (org_id, policy_id, checked_at DESC);
```

| Query `WHERE` Clause | Uses This Index? | Why |
|---|---|---|
| `org_id = 1` | ✅ Full prefix | Matches 1st column |
| `org_id = 1 AND policy_id = 2` | ✅ Full prefix | Matches 1st + 2nd columns |
| `org_id = 1 AND policy_id = 2 AND checked_at >= ...` | ✅ Full index + order | Equality on `(org_id, policy_id)`, range on `checked_at` |
| `org_id = 1 AND checked_at >= ...` | ⚠️ Partial (`org_id` only) | `policy_id` was skipped, so `checked_at` isn't contiguous! |
| `policy_id = 2` | ❌ No (Seq Scan) | Skips leftmost column `org_id`! |

**Why Equality before Range?** If you accidentally index `(org_id, checked_at, policy_id)` and query `WHERE org_id = 1 AND checked_at > '2026-01-01' AND policy_id = 2`, the range scan on `checked_at` breaks sorted ordering for `policy_id`, forcing extra leaf scanning. Put `=` columns first!

---

## 2. Covering, Partial, Expression & GIN Indexes

```sql
-- 1. Covering Index (Index-Only Scan): score is carried in leaf pages for SELECT SUM(score)
CREATE INDEX idx_checks_covering
    ON control_checks (org_id, checked_at DESC)
    INCLUDE (score, max_score);

-- 2. Partial Index: only index active (non-deleted) users -> smaller & faster
CREATE INDEX idx_users_active_org
    ON users (org_id)
    WHERE deleted_at IS NULL;

-- 3. Expression / Functional Index: matches case-insensitive lookup
CREATE INDEX idx_users_lower_email
    ON users (LOWER(email));

-- 4. GIN Index: fast JSONB containment queries (e.g. metadata @> '{"framework": "SOC2"}')
CREATE INDEX idx_policies_metadata_gin
    ON policies USING GIN (metadata_jsonb);
```

---

## 3. Common "Index Killers" (Sargability Traps)

| ❌ Non-Sargable (Kills Index) | ✅ Sargable Rewrite (Uses Index) |
|---|---|
| `WHERE DATE(checked_at) = '2026-12-12'` | `WHERE checked_at >= '2026-12-12' AND checked_at < '2026-12-13'` |
| `WHERE LOWER(email) = 'a@b.com'` *(without functional index)* | Add `INDEX ON users (LOWER(email))` or store normalized lowercase |
| `WHERE email LIKE '%@acme.com'` | Leading `%` cannot use B-tree prefix (use trigram `pg_trgm` GIN if needed) |
| `WHERE org_id + 0 = 5` | `WHERE org_id = 5` |
| `WHERE status != 'passing'` | Low selectivity often falls back to Seq Scan; use partial index if `'failing'` is rare |

---

## 4. Reading `EXPLAIN (ANALYZE, BUFFERS)`

* **`Seq Scan`:** Reads entire table. Normal for tiny tables (<1000 rows) or returning >15–20% of rows; red flag on huge tables for selective lookups!
* **`Index Scan`:** Traverses B-tree, then fetches matching rows from table heap.
* **`Index Only Scan`:** Best! Answers query purely from index leaf pages (`Heap Fetches: 0` when visibility map is clean).
* **`Bitmap Index Scan` + `Bitmap Heap Scan`:** Combines multiple indexes or sorts random heap page IDs into sequential page reads.
* **What to compare:** `estimated rows=` vs `actual rows=`. A 100x mismatch means stale stats — run `ANALYZE table_name;`!
