# SQL 1: Data Types, Constraints & DDL

> **Level:** SDE-II · **Target Dialect:** PostgreSQL (with MySQL/SQLite notes) · **Next:** [Associations & Joins](02-associations-and-joins.md)

## TL;DR

- **Strings:** `CHAR(n)` is fixed-width padded (only for fixed codes like `'IN'`, `'US'`); `VARCHAR(n)` and `TEXT` store variable-length strings identically in PostgreSQL (`VARCHAR(n)` just enforces max length).
- **Money & exact math:** Always use `NUMERIC(p, s)` / `DECIMAL(p, s)` — **never** `FLOAT` / `REAL` (binary rounding errors like `0.1 + 0.2 != 0.3`).
- **Timestamps:** Always use `TIMESTAMPTZ` (`TIMESTAMP WITH TIME ZONE`), which stores instants in UTC and converts on display.
- **Constraints are your last line of defense:** `PK`, `FK ... ON DELETE`, `UNIQUE`, `NOT NULL`, `CHECK` prevent bad data even if a script bypasses your API.

---

## 1. String Types: `CHAR(n)` vs `VARCHAR(n)` vs `TEXT`

| Type | Storage & Behavior | When to Use | Trap |
|---|---|---|---|
| `CHAR(n)` | Fixed width `n`; pads shorter strings with trailing spaces | Strictly fixed-length codes (`CHAR(2)` country code, `CHAR(3)` currency `'USD'`) | Wasted space + trailing-space comparison surprises on variable text |
| `VARCHAR(n)` | Variable length up to `n` characters | Fields with a business max length (e.g. `VARCHAR(255)` email, `VARCHAR(64)` slug) | Picking arbitrary tiny limits (`VARCHAR(20)` for names) causes prod failures later |
| `TEXT` | Variable length, unlimited (up to 1 GB in Postgres) | Descriptions, notes, audit payloads, URLs | In MySQL, `TEXT` cannot be an unbounded key without prefix length; in Postgres, `TEXT` = `VARCHAR` without length check |

**PostgreSQL internals note:** `CHAR(n)`, `VARCHAR(n)`, and `TEXT` all use the same underlying `varlena` representation; `TEXT` is **not** slower than `VARCHAR(n)` in Postgres.

---

## 2. Numeric, Boolean, Time, UUID & JSON Types

| Category | Types | Interview Rule |
|---|---|---|
| **Integers** | `SMALLINT` (2B), `INT`/`INTEGER` (4B, max ~2.1B), `BIGINT` (8B) | Use `BIGINT GENERATED ALWAYS AS IDENTITY` for high-volume event/log PKs (avoid `INT` overflow!) |
| **Exact Decimals** | `NUMERIC(12, 2)` / `DECIMAL(12, 2)` | Money, prices, percentages (`p` = total digits, `s` = digits after decimal) |
| **Floating Point** | `REAL` (4B), `DOUBLE PRECISION` (8B) | Scientific/sensor/embedding metrics only — **never** currency |
| **Boolean** | `BOOLEAN` (`TRUE` / `FALSE` / `NULL`) | Prefer explicit `NOT NULL DEFAULT FALSE` unless unknown matters |
| **Date & Time** | `DATE`, `TIME`, `TIMESTAMPTZ`, `INTERVAL` | Use `TIMESTAMPTZ` for all events (`created_at`, `due_at`); store UTC |
| **Identifiers** | `UUID` (16B native binary) | Prefer UUIDv7 (time-ordered) over random UUIDv4 for B-tree locality; avoid `CHAR(36)` (36B!) |
| **Semi-Structured** | `JSONB` (binary parsed) vs `JSON` (raw text) | Always `JSONB` in Postgres — supports `->`, `->>`, `@>`, and GIN indexes |

---

## 3. Keys, Referential Actions & Constraints

```sql
CREATE TABLE organizations (
    org_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    slug         VARCHAR(64)  NOT NULL UNIQUE,
    plan_tier    VARCHAR(20)  NOT NULL DEFAULT 'free'
                              CHECK (plan_tier IN ('free', 'pro', 'enterprise')),
    country_code CHAR(2)      NOT NULL,
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE users (
    user_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    org_id     BIGINT       NOT NULL REFERENCES organizations(org_id) ON DELETE RESTRICT,
    email      VARCHAR(255) NOT NULL,
    full_name  TEXT,
    manager_id BIGINT       REFERENCES users(user_id) ON DELETE SET NULL,
    is_active  BOOLEAN      NOT NULL DEFAULT TRUE,
    deleted_at TIMESTAMPTZ,
    CONSTRAINT uq_users_org_email UNIQUE (org_id, email)
);
```

### Foreign Key `ON DELETE` Options
* **`ON DELETE RESTRICT` / `NO ACTION` (default, safest):** Blocks deleting an organization if users still exist.
* **`ON DELETE CASCADE`:** Deleting parent deletes children automatically (good for pure dependent join rows like `org_policies`; dangerous on financial/audit tables!).
* **`ON DELETE SET NULL`:** Keeps child row, clears FK (`manager_id` becomes `NULL` if a manager leaves).

### `CHECK` vs DB `ENUM` vs Lookup Table
* `CHECK (status IN ('open', 'passed', 'failed'))`: Easy to alter (`DROP CONSTRAINT` / `ADD CONSTRAINT`), portable across DBs.
* `CREATE TYPE status_enum AS ENUM (...)`: Compact (4B), but removing/renaming enum values in Postgres is awkward.
* **Lookup table** (`statuses(code PRIMARY KEY, ...)`): Best when statuses carry metadata (display label, SLA hours) or change dynamically.
