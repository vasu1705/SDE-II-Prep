-- ============================================================================
-- SQL MASTER INTERVIEW SCRIPT (PostgreSQL 14+)
-- Domain: Multi-Tenant Compliance Platform (Orgs, Users, Policies, Checks)
-- Covers: Data Types -> Constraints -> M:N Association Table -> All Joins
--      -> NULL / COALESCE / NULLIF -> Subqueries / CTEs / Window Functions
--      -> Composite, Covering, Partial, Functional, GIN Indexes & EXPLAIN
-- ============================================================================

-- Clean slate for re-runs
DROP TABLE IF EXISTS control_checks CASCADE;
DROP TABLE IF EXISTS org_policies CASCADE;
DROP TABLE IF EXISTS policies CASCADE;
DROP TABLE IF EXISTS users CASCADE;
DROP TABLE IF EXISTS organizations CASCADE;

-- ============================================================================
-- 1. DDL: DATA TYPES & CONSTRAINTS
-- ============================================================================
CREATE TABLE organizations (
    org_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_id  UUID         NOT NULL DEFAULT gen_random_uuid() UNIQUE,
    slug         VARCHAR(64)  NOT NULL UNIQUE,       -- variable up to 64 chars
    plan_tier    VARCHAR(20)  NOT NULL DEFAULT 'free'
                              CHECK (plan_tier IN ('free', 'pro', 'enterprise')),
    country_code CHAR(2)      NOT NULL,              -- fixed 2-char ISO country
    annual_arr   NUMERIC(12, 2) NOT NULL DEFAULT 0.00 CHECK (annual_arr >= 0),
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE users (
    user_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    org_id       BIGINT       NOT NULL REFERENCES organizations(org_id) ON DELETE RESTRICT,
    email        VARCHAR(255) NOT NULL,
    display_name VARCHAR(100),                       -- nullable to demo COALESCE chains
    full_name    TEXT,
    manager_id   BIGINT       REFERENCES users(user_id) ON DELETE SET NULL, -- self-FK
    is_active    BOOLEAN      NOT NULL DEFAULT TRUE,
    deleted_at   TIMESTAMPTZ,
    CONSTRAINT uq_users_org_email UNIQUE (org_id, email)
);

CREATE TABLE policies (
    policy_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code           VARCHAR(32) NOT NULL UNIQUE,
    title          TEXT        NOT NULL,
    severity       VARCHAR(16) NOT NULL CHECK (severity IN ('low', 'medium', 'high')),
    metadata_jsonb JSONB       NOT NULL DEFAULT '{}'::jsonb
);

-- M:N Association / Junction Table with composite PK + association attributes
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

CREATE TABLE control_checks (
    check_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    org_id       BIGINT        NOT NULL REFERENCES organizations(org_id) ON DELETE CASCADE,
    policy_id    BIGINT        NOT NULL REFERENCES policies(policy_id) ON DELETE RESTRICT,
    score        NUMERIC(6, 2) NOT NULL CHECK (score >= 0),
    max_score    NUMERIC(6, 2) NOT NULL CHECK (max_score >= 0), -- 0 allowed to demo NULLIF
    bonus_points NUMERIC(6, 2),                                 -- nullable to demo COALESCE
    checked_at   TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    notes        TEXT
);

-- ============================================================================
-- 2. SEED DATA (Including NULLs, hierarchy, and edge cases)
-- ============================================================================
INSERT INTO organizations (slug, plan_tier, country_code, annual_arr) VALUES
    ('acme-corp',   'enterprise', 'US', 120000.00),
    ('beta-labs',   'pro',        'IN', 18000.50),
    ('gamma-start', 'free',       'GB', 0.00);       -- intentionally has 0 policies/checks

INSERT INTO users (org_id, email, display_name, full_name, manager_id, is_active, deleted_at) VALUES
    (1, 'ceo@acme.com',   NULL,         'Alice CEO',   NULL, TRUE,  NULL),
    (1, 'vp@acme.com',    'Bob V.',     'Bob VP',      1,    TRUE,  NULL),
    (1, 'dev@acme.com',   NULL,         NULL,          2,    TRUE,  NULL),
    (1, 'old@acme.com',   NULL,         'Old User',    2,    FALSE, NOW() - INTERVAL '30 days'),
    (2, 'lead@beta.io',   'Priya',      'Priya Lead',  NULL, TRUE,  NULL);

INSERT INTO policies (code, title, severity, metadata_jsonb) VALUES
    ('SOC2-MFA', 'Enforce MFA for all users',       'high',   '{"framework": "SOC2", "auto": true}'),
    ('SOC2-ENC', 'Encrypt storage at rest',         'high',   '{"framework": "SOC2", "auto": true}'),
    ('GDPR-RET', 'Data retention policy published', 'medium', '{"framework": "GDPR", "auto": false}'),
    ('ISO-LOG',  'Centralized audit logging',       'low',    '{"framework": "ISO27001"}'); -- unassigned

INSERT INTO org_policies (org_id, policy_id, status, due_at, exempted_reason) VALUES
    (1, 1, 'passing', NOW() + INTERVAL '30 days', NULL),
    (1, 2, 'failing', NOW() + INTERVAL '5 days',  NULL),
    (1, 3, 'exempt',  NULL,                       '   '),  -- whitespace to demo NULLIF(TRIM(...))
    (2, 1, 'failing', NOW() + INTERVAL '2 days',  NULL);

INSERT INTO control_checks (org_id, policy_id, score, max_score, bonus_points, checked_at, notes) VALUES
    (1, 1, 95.00, 100.00, 5.00, NOW() - INTERVAL '2 days', 'MFA enabled'),
    (1, 1, 98.00, 100.00, NULL, NOW() - INTERVAL '1 day',  'Re-verified'),
    (1, 2, 40.00, 100.00, NULL, NOW() - INTERVAL '1 day',  '1 unencrypted bucket'),
    (2, 1, 0.00,  0.00,   NULL, NOW() - INTERVAL '3 hours','Pending baseline'); -- max_score=0 edge case

-- ============================================================================
-- 3. JOINS & ASSOCIATIONS
-- ============================================================================

-- 3A. INNER JOIN: orgs with assigned policies
SELECT o.slug, p.code, op.status
FROM organizations o
INNER JOIN org_policies op ON op.org_id = o.org_id
INNER JOIN policies p      ON p.policy_id = op.policy_id;

-- 3B. LEFT JOIN + ON vs WHERE trap:
-- Keep ALL organizations, attaching ONLY 'failing' policies
SELECT o.slug, p.code, op.status
FROM organizations o
LEFT JOIN org_policies op ON op.org_id = o.org_id AND op.status = 'failing'
LEFT JOIN policies p      ON p.policy_id = op.policy_id;

-- 3C. RIGHT JOIN & FULL OUTER JOIN (for completeness / diffing)
SELECT o.slug, p.code, op.status
FROM org_policies op
RIGHT JOIN policies p      ON p.policy_id = op.policy_id
LEFT  JOIN organizations o ON o.org_id = op.org_id;

SELECT o.slug, p.code, op.status
FROM organizations o
FULL OUTER JOIN org_policies op ON op.org_id = o.org_id
FULL OUTER JOIN policies p      ON p.policy_id = op.policy_id;

-- 3D. Anti-Join (LEFT JOIN + IS NULL): orgs with ZERO policies assigned
SELECT o.org_id, o.slug
FROM organizations o
LEFT JOIN org_policies op ON op.org_id = o.org_id
WHERE op.org_id IS NULL;

-- 3E. SELF JOIN: employee -> manager
SELECT u.email AS employee, COALESCE(mgr.full_name, 'Top of Org') AS manager
FROM users u
LEFT JOIN users mgr ON mgr.user_id = u.manager_id
WHERE u.deleted_at IS NULL;

-- 3F. CROSS JOIN + LEFT JOIN: compliance gap matrix (every org × every high-severity policy)
SELECT o.slug, p.code, COALESCE(op.status, 'unassigned') AS status
FROM organizations o
CROSS JOIN policies p
LEFT JOIN org_policies op ON op.org_id = o.org_id AND op.policy_id = p.policy_id
WHERE p.severity = 'high'
ORDER BY o.slug, p.code;

-- ============================================================================
-- 4. NULLS, ALL FORMS OF COALESCE, NULLIF & CASE
-- ============================================================================

-- 4A. Multi-column COALESCE fallback + NULL-poisoning prevention + NULLIF(TRIM)
SELECT u.user_id,
       COALESCE(u.display_name, u.full_name, u.email, 'Anonymous') AS label
FROM users u;

SELECT op.org_id, op.policy_id,
       COALESCE(NULLIF(TRIM(op.exempted_reason), ''), 'No exemption reason') AS reason,
       COALESCE(op.due_at, '9999-12-31'::timestamptz) AS sort_due
FROM org_policies op
ORDER BY sort_due ASC;

-- 4B. Safe math & division (COALESCE + NULLIF prevents division by zero)
SELECT check_id,
       score + COALESCE(bonus_points, 0) AS adjusted_score,
       ROUND(COALESCE(score * 100.0 / NULLIF(max_score, 0), 0), 2) AS pct
FROM control_checks;

-- 4C. COALESCE around aggregates after LEFT JOIN + HAVING + FILTER
SELECT o.slug,
       COUNT(c.check_id)                                     AS total_checks,
       COALESCE(SUM(c.score), 0)                             AS total_score,
       COUNT(op.policy_id) FILTER (WHERE op.status = 'failing') AS failing_policies
FROM organizations o
LEFT JOIN control_checks c ON c.org_id = o.org_id
LEFT JOIN org_policies op  ON op.org_id = o.org_id AND op.policy_id = c.policy_id
GROUP BY o.org_id, o.slug
HAVING COALESCE(SUM(c.score), 0) >= 0;

-- ============================================================================
-- 5. SUBQUERIES, NOT IN TRAP, CTEs, RECURSIVE CTE & WINDOW FUNCTIONS
-- ============================================================================

-- 5A. Inline view + Scalar subquery
SELECT o.slug,
       (SELECT COUNT(*) FROM users u WHERE u.org_id = o.org_id AND u.deleted_at IS NULL) AS active_users
FROM organizations o;

-- 5B. NOT IN + NULL trap vs NOT EXISTS: find users who are NOT managers
-- (Remember: users.manager_id contains NULL, so `NOT IN (SELECT manager_id FROM users)` returns 0 rows!)
SELECT u.user_id, u.email
FROM users u
WHERE NOT EXISTS (
    SELECT 1 FROM users sub WHERE sub.manager_id = u.user_id
);

-- 5C. ALL / ANY comparison: checks scoring strictly higher than ALL checks for org 2
SELECT check_id, org_id, score
FROM control_checks
WHERE score > ALL (SELECT score FROM control_checks WHERE org_id = 2);

-- 5D. CTE + Window Function (Top-1 latest check per org, tie-safe)
WITH ranked_checks AS (
    SELECT c.*,
           ROW_NUMBER() OVER (PARTITION BY c.org_id ORDER BY c.checked_at DESC, c.check_id DESC) AS rn,
           AVG(c.score) OVER (PARTITION BY c.org_id) AS org_avg_score
    FROM control_checks c
)
SELECT org_id, check_id, score, ROUND(org_avg_score, 2) AS org_avg_score, checked_at
FROM ranked_checks
WHERE rn = 1;

-- 5E. Recursive CTE: walk reporting hierarchy upward from user_id = 3
WITH RECURSIVE chain AS (
    SELECT user_id, email, manager_id, 0 AS level
    FROM users
    WHERE user_id = 3
    UNION ALL
    SELECT m.user_id, m.email, m.manager_id, c.level + 1
    FROM users m
    JOIN chain c ON m.user_id = c.manager_id
    WHERE c.level < 20
)
SELECT * FROM chain;

-- ============================================================================
-- 6. INDEXING & EXPLAIN ANALYZE
-- ============================================================================

-- Composite index (Equality columns first: org_id, policy_id -> Range/Sort last: checked_at DESC)
CREATE INDEX idx_checks_org_policy_time
    ON control_checks (org_id, policy_id, checked_at DESC);

-- Covering index (Index-Only Scan with INCLUDE)
CREATE INDEX idx_checks_org_covering
    ON control_checks (org_id, checked_at DESC)
    INCLUDE (score, max_score);

-- Partial index (only active, non-deleted users)
CREATE INDEX idx_users_active_org
    ON users (org_id)
    WHERE deleted_at IS NULL;

-- Expression / functional index (case-insensitive email search)
CREATE INDEX idx_users_lower_email
    ON users (LOWER(email));

-- GIN index for JSONB containment
CREATE INDEX idx_policies_metadata_gin
    ON policies USING GIN (metadata_jsonb);

ANALYZE;

-- Check query plans:
EXPLAIN (ANALYZE, BUFFERS)
SELECT org_id, score, max_score
FROM control_checks
WHERE org_id = 1
ORDER BY checked_at DESC;

EXPLAIN (ANALYZE, BUFFERS)
SELECT policy_id, code
FROM policies
WHERE metadata_jsonb @> '{"framework": "SOC2"}';
