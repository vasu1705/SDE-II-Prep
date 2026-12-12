# SQL Mastery (Data Types → Associations → Subqueries → Indexing)

[← Back to Databases](../README.md)

Concept-wise SQL reference + runnable PostgreSQL master script tailored for backend SDE-II interviews.

| # | Resource | Covers |
|---|---|---|
| 1 | [Data Types, Constraints & DDL](01-datatypes-constraints-and-ddl.md) | `CHAR` vs `VARCHAR` vs `TEXT`, `NUMERIC` vs `FLOAT`, `TIMESTAMPTZ`, `UUID`, `JSONB`, `PK`/`FK`/`ON DELETE`/`CHECK` |
| 2 | [Associations & Joins](02-associations-and-joins.md) | 1:1, 1:N, M:N association table (`org_policies`), `INNER`/`LEFT`/`RIGHT`/`FULL`/`SELF`/`CROSS` joins, anti-joins, `ON` vs `WHERE` trap |
| 3 | [`NULL`, `COALESCE`, Subqueries & CTEs](03-nulls-coalesce-subqueries-and-ctes.md) | 3-valued logic, 5 forms of `COALESCE`, `NULLIF`, `CASE`/`FILTER`, scalar/correlated/`EXISTS`/`NOT IN`+`NULL` trap, CTEs, recursive CTEs, `ROW_NUMBER()` |
| 4 | [Indexing & Query Plans](04-indexing-and-query-plans.md) | B-tree composite order (leftmost prefix + equality-before-range), `INCLUDE` covering, partial, functional, GIN indexes, index killers, `EXPLAIN (ANALYZE, BUFFERS)` |
| 5 | [master-script.sql](master-script.sql) | Complete end-to-end PostgreSQL script combining DDL, seed data, joins, `COALESCE`, subqueries, CTEs, windows, indexes, and `EXPLAIN ANALYZE` |
