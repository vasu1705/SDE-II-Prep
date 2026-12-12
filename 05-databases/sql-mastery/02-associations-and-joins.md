# SQL 2: Associations & Joins

> **Level:** SDE-II · **Prereqs:** [Data Types & DDL](01-datatypes-constraints-and-ddl.md) · **Next:** [NULLs, COALESCE & Subqueries](03-nulls-coalesce-and-subqueries.md)

## TL;DR

- **Many-to-Many (M:N) always needs an association (junction) table** with FKs to both sides — and in real systems, it usually carries **payload columns** (`status`, `assigned_at`, `exempted_reason`).
- **Standardize on `LEFT JOIN` over `RIGHT JOIN`** for readability; use `FULL OUTER JOIN` for reconciliation; use `LEFT JOIN ... WHERE right.pk IS NULL` for **anti-joins**.
- **Critical trap:** Filtering the right-hand table in `WHERE` (instead of `ON`) silently converts a `LEFT JOIN` into an `INNER JOIN`!

---

## 1. Modeling Associations (1:1, 1:N, M:N)

| Relationship | How to Model | Example |
|---|---|---|
| **1 : 1** | Child FK with `UNIQUE` (or shared PK) | `users(user_id)` ↔ `user_security_profiles(user_id PK/FK)` |
| **1 : N** | FK on the "many" side | `organizations(1)` → `users(N)` via `users.org_id` |
| **M : N (Association Table)** | Junction table with two FKs + composite PK `(a_id, b_id)` | `organizations` ↔ `org_policies` ↔ `policies` |

```sql
CREATE TABLE policies (
    policy_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code      VARCHAR(32) NOT NULL UNIQUE,   -- e.g. 'SOC2-MFA', 'SOC2-ENC'
    title     TEXT        NOT NULL,
    severity  VARCHAR(16) NOT NULL CHECK (severity IN ('low', 'medium', 'high'))
);

-- M:N Association Table with composite PK + association attributes
CREATE TABLE org_policies (
    org_id          BIGINT      NOT NULL REFERENCES organizations(org_id) ON DELETE CASCADE,
    policy_id       BIGINT      NOT NULL REFERENCES policies(policy_id) ON DELETE RESTRICT,
    status          VARCHAR(16) NOT NULL DEFAULT 'pending'
                                CHECK (status IN ('pending', 'passing', 'failing', 'exempt')),
    assigned_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    due_at          TIMESTAMPTZ,
    exempted_reason TEXT,
    PRIMARY KEY (org_id, policy_id)
);
```

*Composite PK `(org_id, policy_id)` vs surrogate `id`:* A composite PK automatically prevents duplicate assignments **and** indexes `org_id` first. Add a surrogate `org_policy_id` + `UNIQUE (org_id, policy_id)` only if child tables need a single-column FK to `org_policies`.

---

## 2. All Join Types Compared

| Join | Keeps | Right-side Missing Columns | Typical Interview Use Case |
|---|---|---|---|
| `INNER JOIN` | Only matching rows | N/A | Active users with their org name |
| `LEFT JOIN` | All left rows + matches | `NULL` | Every org and its check count (including orgs with 0 checks!) |
| `RIGHT JOIN` | All right rows + matches | `NULL` on left | Every policy even if 0 orgs adopted it *(usually rewritten as `LEFT JOIN`)* |
| `FULL OUTER JOIN` | All rows from both sides | `NULL` on whichever side missed | Diffing / reconciling billing vs Stripe or expected vs actual state |
| `SELF JOIN` | Table joined to itself (alias `u` & `mgr`) | `NULL` if top of tree | Employee → Manager name, finding duplicates |
| `CROSS JOIN` | Cartesian product ($M \times N$) | N/A | Generating every `(org, mandatory_policy)` grid before checking gaps |

### Quick Examples

```sql
-- 1. LEFT JOIN + Anti-Join: find orgs that have NO policies assigned yet
SELECT o.org_id, o.slug
FROM organizations o
LEFT JOIN org_policies op ON op.org_id = o.org_id
WHERE op.org_id IS NULL;

-- 2. SELF JOIN: employee and their manager (LEFT so CEO with manager_id IS NULL still appears)
SELECT u.full_name AS employee,
       COALESCE(mgr.full_name, 'No Manager') AS manager
FROM users u
LEFT JOIN users mgr ON mgr.user_id = u.manager_id;

-- 3. CROSS JOIN + LEFT JOIN: compliance gap matrix (every org × every high-severity policy)
SELECT o.slug, p.code, COALESCE(op.status, 'unassigned') AS status
FROM organizations o
CROSS JOIN policies p
LEFT JOIN org_policies op
       ON op.org_id = o.org_id AND op.policy_id = p.policy_id
WHERE p.severity = 'high';
```

---

## 3. The `ON` vs `WHERE` Trap on `LEFT JOIN`

Suppose you want **all organizations**, plus any `'failing'` policies if they have them:

```sql
-- ❌ BUG: WHERE op.status = 'failing' discards every row where op.status IS NULL!
-- This silently turns the LEFT JOIN into an INNER JOIN (orgs with 0 failing policies disappear).
SELECT o.slug, op.policy_id
FROM organizations o
LEFT JOIN org_policies op ON op.org_id = o.org_id
WHERE op.status = 'failing';

-- ✅ CORRECT: Filter the optional right table inside ON so unmatched orgs stay with NULLs.
SELECT o.slug, op.policy_id
FROM organizations o
LEFT JOIN org_policies op
       ON op.org_id = o.org_id
      AND op.status = 'failing';
```

**Rule:** Conditions restricting **which left rows exist** go in `WHERE`; conditions restricting **which right rows attach** go in `ON`.
