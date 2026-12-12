# SQL 3: `NULL`, `COALESCE`, Subqueries & CTEs

> **Level:** SDE-II · **Prereqs:** [Associations & Joins](02-associations-and-joins.md) · **Next:** [Indexing & Query Plans](04-indexing-and-query-plans.md)

## TL;DR

- **Three-valued logic (`TRUE`, `FALSE`, `UNKNOWN`):** `NULL = NULL` and `NULL != 5` are **both `UNKNOWN`** (treated as false in `WHERE`). Use `IS NULL`, `IS NOT NULL`, and `IS DISTINCT FROM`.
- **`COALESCE(a, b, ...)`** returns the first non-`NULL` argument (short-circuits!). Essential for fallbacks, preventing `NULL` arithmetic poisoning, `LEFT JOIN` aggregate defaults (`0` instead of `NULL`), and safe division with `NULLIF`.
- **Never write `WHERE col NOT IN (SELECT ...)` if the subquery can return a `NULL`:** it silently returns **0 rows**! Always use **`NOT EXISTS`**.
- **Subquery vs CTE vs Window Function:** Use `EXISTS` for semi/anti-joins, `WITH` CTEs for readable multi-step pipelines, and `ROW_NUMBER() OVER (PARTITION BY ...)` instead of slow correlated subqueries for Top-N per group.

---

## 1. Three-Valued Logic & `NULL`-Safe Comparisons

| Expression | Result | Why |
|---|---|---|
| `exempted_reason = NULL` | `UNKNOWN` (falsy in `WHERE`) | Never use `= NULL` |
| `exempted_reason IS NULL` | `TRUE` or `FALSE` | Always use `IS [NOT] NULL` |
| `status != 'exempt'` when `status IS NULL` | `UNKNOWN` (row dropped!) | `NULL != 'exempt'` is NOT `TRUE` |
| `status IS DISTINCT FROM 'exempt'` | `TRUE` when `status IS NULL` | PostgreSQL / SQL-standard null-safe `!=` |

---

## 2. All Forms of `COALESCE`, `NULLIF` & `CASE`

`COALESCE(expr_1, expr_2, ..., expr_n)` evaluates arguments left-to-right and stops at the first non-`NULL` value (all arguments must share a compatible type).

### Form 1: Simple Fallback & Multi-Column Priority Chain
```sql
SELECT user_id,
       COALESCE(full_name, email, 'Unknown User') AS display_name
FROM users;
```

### Form 2: Preventing `NULL` Poisoning in Math & Strings
In SQL, `100 + NULL` is `NULL`, and `'org: ' || NULL` is `NULL` (`CONCAT` skips `NULL`, `||` poisons).
```sql
SELECT check_id,
       score + COALESCE(bonus_points, 0) AS total_score
FROM control_checks;
```

### Form 3: `COALESCE` Around Aggregates After `LEFT JOIN`
*(Classic trap: `COUNT(col)` returns `0` for empty groups, **but `SUM(col)` / `AVG(col)` returns `NULL`**!)*
```sql
SELECT o.slug,
       COUNT(c.check_id)           AS total_checks,
       COALESCE(SUM(c.score), 0)   AS total_score    -- turns NULL (no rows) into 0
FROM organizations o
LEFT JOIN control_checks c ON c.org_id = o.org_id
GROUP BY o.org_id, o.slug;
```

### Form 4: `COALESCE` + `NULLIF` for Safe Division & Blank Strings
`NULLIF(a, b)` returns `NULL` if `a = b`, else `a`:
```sql
-- 1. Safe division: avoids ERROR: division by zero when max_score = 0
SELECT check_id,
       ROUND(COALESCE(score::numeric * 100.0 / NULLIF(max_score, 0), 0), 2) AS pct
FROM control_checks;

-- 2. Treat empty/whitespace string as NULL so COALESCE falls back cleanly
SELECT COALESCE(NULLIF(TRIM(exempted_reason), ''), 'No reason provided') AS reason
FROM org_policies;
```

### Form 5: Sorting Fallbacks & Conditional Aggregation (`CASE` / `FILTER`)
```sql
-- Sort upcoming due dates first, missing due dates last (or use NULLS LAST)
SELECT org_id, policy_id, due_at
FROM org_policies
ORDER BY COALESCE(due_at, '9999-12-31'::timestamptz) ASC;

-- Conditional aggregation (Postgres FILTER vs portable CASE)
SELECT org_id,
       COUNT(*) FILTER (WHERE status = 'passing')                       AS passing_cnt,
       SUM(CASE WHEN status = 'failing' THEN 1 ELSE 0 END)              AS failing_cnt
FROM org_policies
GROUP BY org_id;
```

---

## 3. Subquery Forms (and the `NOT IN` Trap)

| Form | Where Used | How It Runs | Best Alternative |
|---|---|---|---|
| **Scalar subquery** | `SELECT` or `WHERE x = (...)` | Must return **<= 1 row, 1 col** (else runtime error!) | `JOIN` or `LATERAL` |
| **Inline view** | `FROM (SELECT ...) sub` | Derived table scoped to query | `WITH` CTE for readability |
| **Correlated subquery** | References outer column `o.org_id` | Re-evaluated conceptually per outer row | `JOIN` + `GROUP BY` or Window function |
| **`EXISTS` / `NOT EXISTS`** | `WHERE EXISTS (SELECT 1 ...)` | Short-circuits on **first** match; immune to `NULL`s | Preferred for existence / anti-joins |
| **`IN` / `NOT IN`** | `WHERE id IN (SELECT ...)` | Compares values against list | Safe for `IN`, **DANGEROUS for `NOT IN`**! |
| **`ANY` / `ALL`** | `WHERE score > ALL (SELECT ...)` | Compare against every/any returned row | `> (SELECT MAX(...))` |

### The Deadly `NOT IN` + `NULL` Trap
```sql
-- Suppose users.manager_id contains [1, 2, NULL].
-- ❌ BUG: Returns ZERO rows! Because: u.user_id NOT IN (1, 2, NULL)
--        expands to: u.user_id != 1 AND u.user_id != 2 AND u.user_id != NULL
--        and "!= NULL" is UNKNOWN, making the whole AND expression UNKNOWN!
SELECT u.user_id, u.email
FROM users u
WHERE u.user_id NOT IN (SELECT manager_id FROM users);

-- ✅ FIX: Always use NOT EXISTS (or filter WHERE manager_id IS NOT NULL inside IN)
SELECT u.user_id, u.email
FROM users u
WHERE NOT EXISTS (
    SELECT 1 FROM users sub WHERE sub.manager_id = u.user_id
);
```

### Correlated Subquery vs `EXISTS` vs Window Function (`ROW_NUMBER`)
```sql
-- Goal: Get the LATEST control check per organization.

-- Approach A: Correlated subquery (fine with index on (org_id, checked_at DESC), fails on ties)
SELECT c.*
FROM control_checks c
WHERE c.checked_at = (
    SELECT MAX(c2.checked_at)
    FROM control_checks c2
    WHERE c2.org_id = c.org_id
);

-- Approach B (Interview Gold Standard): CTE + ROW_NUMBER() window function (handles ties cleanly!)
WITH ranked_checks AS (
    SELECT c.*,
           ROW_NUMBER() OVER (PARTITION BY c.org_id ORDER BY c.checked_at DESC, c.check_id DESC) AS rn
    FROM control_checks c
)
SELECT check_id, org_id, policy_id, score, checked_at
FROM ranked_checks
WHERE rn = 1;
```

---

## 4. Recursive CTE (`WITH RECURSIVE`) for Org Hierarchies

Great for manager chains, category trees, or folder paths:
```sql
WITH RECURSIVE reporting_chain AS (
    -- Anchor: start at a specific employee
    SELECT user_id, full_name, manager_id, 0 AS depth
    FROM users
    WHERE user_id = 4

    UNION ALL

    -- Recursive step: walk upward to each manager
    SELECT mgr.user_id, mgr.full_name, mgr.manager_id, rc.depth + 1
    FROM users mgr
    JOIN reporting_chain rc ON mgr.user_id = rc.manager_id
    WHERE rc.depth < 20  -- cycle safety guard
)
SELECT * FROM reporting_chain;
```
