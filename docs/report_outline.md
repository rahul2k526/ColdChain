# Project report outline

**Title:** Cold-Chain Tracker for Vaccines and Medicines - a tamper-evident relational ledger with
rule-based and machine-learning excursion detection
**Course:** Database Management Systems (5th semester) | **Stack:** PostgreSQL 16, Python 3.11

Suggested length: 25-35 pages + appendices. Numbers in brackets point to the files that hold the evidence.

---

## 1. Introduction (1-2 pages)
* Problem: vaccines lose potency outside their storage band (2-8 C, -25 to -15 C, -90 to -60 C), and the
  damage is invisible to the eye. Two questions every inspector asks: *was this lot kept cold?* and
  *who had it, when?* (cite a WHO / national immunisation programme source on cold-chain wastage here).
* Objectives: (1) a normalised schema for the supply chain, (2) a database that detects excursions itself,
  (3) custody and excursion records that cannot be silently altered, (4) an ML add-on that is compared
  honestly with the SQL rules.
* Scope and assumptions: synthetic but realistic data; single PostgreSQL instance; Ganache only as a bonus.

## 2. Requirements (1-2 pages)
* Actors: manufacturer, transporter, inspector, admin (+ system scheduler).
* Functional: register batches, plan shipments, record handoffs, ingest sensor readings, detect
  excursions, quarantine, dashboards, verify integrity.
* Non-functional: integrity, auditability, least privilege, query performance on 1M+ readings.

## 3. Database design (5-6 pages)
* 3.1 ER diagram [`docs/ER_diagram.md`] and walkthrough of each entity.
* 3.2 Special modelling: one `custodians` table for facilities and vehicles (discriminator + CHECKs), one
  `organizations` table for manufacturers and carriers; recursive `batches.parent_batch_id`;
  M:N resolutions; why the ledger has no FKs; why 15 tables (what is derived instead of stored).
* 3.3 Relational schema with all constraints (PK/FK/UNIQUE/CHECK/EXCLUDE/generated column) [`sql/01_schema.sql`].
* 3.4 Normalisation: FD list, BCNF proof per table, the deliberate exceptions [`docs/normalization.md`].
* 3.5 Integrity rules that need triggers (cross-row/cross-table) [`sql/03_procedures.sql` section 1].

## 4. Tamper-evident ledger (3-4 pages)
* Hash-chain formula, genesis block, canonical serialisation (UTC timestamps, JSONB text).
* Triggers: capture (AFTER INSERT on handoffs/excursions/quarantines), hash-chain (BEFORE INSERT,
  advisory lock), append-only (BEFORE UPDATE/DELETE/TRUNCATE), guard against direct inserts.
* `verify_ledger()`, `verify_ledger_all()`, `audit_source_vs_ledger()`, Merkle root.
* Threat model table: what is detected (edit, edit+rehash, delete, source edit) and what is not
  (full rewrite, tail truncation) -> external anchoring [`demos/tamper_demo.md`].
* Screenshot evidence of the tamper demo.

## 5. Stored procedures and business logic (2-3 pages)
* `register_handoff()` validation steps (lock, chain, storage class, leg match, status).
* `split_batch()`, `quarantine_batch()` / `release_quarantine()`, `flag_excursions()` (gaps-and-islands),
  `refresh_dashboards()` procedure (COMMIT inside a procedure vs a function).

## 6. Advanced SQL (4-5 pages)
* Table: query number -> technique -> business question [`sql/06_queries.sql`].
* Explain 5-6 in depth with output: Q1 (LEAD), Q4 (gaps-and-islands), Q6/Q9 (recursive genealogy and recall
  impact), Q11/Q12 (ROLLUP/CUBE), Q17 (LATERAL), Q22 (running total).
* Views and materialized views; `security_invoker`; `REFRESH ... CONCURRENTLY` and its unique index.

## 7. Transactions and concurrency (2-3 pages)
* Race condition timeline, FOR UPDATE fix, SERIALIZABLE fix, deadlock + ordered locking
  [`demos/concurrency.md`, `python/concurrency_demo.py` output].
* ACID mapping: atomic handoff+ledger, consistency via constraints, isolation levels, durability (WAL).

## 8. Physical design and performance (3 pages)
* Monthly range partitioning, partition pruning, DEFAULT partition, retention by DETACH.
* B-tree vs BRIN vs partial index; index sizes.
* Results table and plans [`docs/benchmark_results.md`, `sql/07_indexing_partitioning.sql`].
* Discuss the case where partitioning was slower (W4) - honest trade-off.

## 9. Security (2 pages)
* Role hierarchy, GRANT/REVOKE matrix (role x object x privilege).
* RLS policies and why they are role-specific (acyclic policy graph); views with `security_invoker`;
  materialized views bypass RLS -> restricted.
* Test results T1-T13 [`sql/tests/test_security.sql`].

## 10. AI component (3-4 pages)
* Feature engineering in SQL (window functions, normalisation by class band) [`sql/08_ml.sql`].
* Isolation Forest vs SQL rule: precision/recall against simulation ground truth, recall per anomaly type.
* Random Forest trained on rule labels: rf_full vs rf_reduced vs logistic regression; label leakage discussion.
* Write-back to `batch_risk_scores`, `v_batch_risk`, `v_ml_only_anomalies` [`docs/ml_results.md`].

## 11. Data generation (1 page)
* Seeded simulation; journey model; injected anomaly types; volumes (table from generator log).

## 12. Testing (1 page)
* Ledger tests L1-L7, security tests T1-T13, integrity queries Q20/Q24 returning 0 rows.

## 13. Conclusion and future work (1 page)
* TimescaleDB/continuous aggregates, streaming ingestion (Kafka -> COPY), digital signatures per
  custodian (pgcrypto `pgp_sign`), smart contract for anchoring, real IoT data, GDPR-style retention.

## Appendices
* A. Full DDL; B. All 25 queries with sample output; C. Generator parameters; D. Run instructions (README);
  E. Viva Q&A [`docs/viva_questions.md`].

---

### Suggested 3-week plan (one student)

| Week | Days | Work |
|---|---|---|
| 1 | 1-2 | docker-compose, schema, ER diagram, normalisation notes |
| 1 | 3-5 | ledger + triggers + procedures; ledger tests |
| 1 | 6-7 | data generator, first full load |
| 2 | 8-10 | 25 queries, views, materialized views |
| 2 | 11-12 | partitioning, indexes, benchmarks |
| 2 | 13-14 | roles, RLS, security tests; concurrency demo |
| 3 | 15-17 | ML features, Isolation Forest, Random Forest, write-back, results |
| 3 | 18-19 | report writing, screenshots |
| 3 | 20-21 | viva preparation, optional Ganache anchoring, buffer |
