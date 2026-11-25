# Likely viva questions with short answers

### The 15 most likely

1. **Why is your ledger "tamper-evident" and not "tamper-proof"?**
   A superuser can still change rows (e.g. disable a trigger). What they cannot do is change them
   *without detection*: every block's hash covers the previous block's hash, so any edit breaks
   either the block's own hash or the next block's `prev_hash`, and `verify_ledger()` reports the first
   broken block.

2. **What exactly goes into `row_hash`?**
   SHA-256 (pgcrypto `digest`) of `prev_hash | block_no | event_type | entity_table | entity_id | payload::text
   | created_at (UTC, microseconds) | created_by`. Timestamps are rendered in UTC so the hash never depends on
   the session time zone; JSONB text is canonical (keys sorted, whitespace normalised).

3. **What if the attacker re-hashes every block after the one they edited?**
   Then the chain is internally consistent and `verify_ledger()` passes. That is the limit of any
   self-contained hash chain. The fix is to publish the Merkle root outside the attacker's control
   (`anchor_ganache.py` puts it in an Ethereum transaction); `verify_ledger.py --rpc` then reports MISMATCH.
   The same applies to truncating the newest blocks.

4. **Why a BEFORE INSERT trigger for the hash but an AFTER INSERT trigger for capture?**
   BEFORE INSERT on `ledger` can still modify `NEW` (set block_no, prev_hash, row_hash). Capture on
   `custody_handoffs` is AFTER INSERT so only rows that passed all constraints are sealed, with their
   final generated values (identity id, generated columns). Both run in the same transaction, so a rollback
   removes both.

5. **How do you stop two concurrent transactions from forking the chain?**
   `pg_advisory_xact_lock()` inside the BEFORE INSERT trigger serialises appends until commit, and
   `UNIQUE (prev_hash)` would reject a second block pointing at the same parent.

6. **Explain the double-handoff race and your two fixes.**
   Two sessions read "holder = warehouse" under READ COMMITTED and both insert a handoff - custody forks
   (write skew). Fix 1: `SELECT ... FOR UPDATE` on the batch row in `register_handoff()`; the second session
   waits, re-reads, and is rejected. Fix 2: SERIALIZABLE (SSI) detects the read/write dependency cycle and
   aborts one transaction with SQLSTATE 40001; the application retries.

7. **How did you produce and fix a deadlock?**
   Session A locks batch 1 then 2, session B locks 2 then 1 -> cycle; after `deadlock_timeout` PostgreSQL
   aborts one with 40P01. Fix: always lock in a global order (`ORDER BY batch_id FOR UPDATE`).

8. **Is your schema in BCNF? Give an exception.**
   Every table's determinants are candidate keys. The conscious exception is `custodians.city -> state`
   (kept for simplicity). We also avoided a `carrier_id` column in `shipment_legs` because
   `leg_id -> shipment_id -> carrier_id` would be transitive; a trigger enforces the vehicle/carrier rule instead.

9. **Why one `custodians` table for facilities and vehicles?**
   A handoff goes between any two holders - facility or vehicle - so one table gives one FK pair
   (`from_custodian_id`, `to_custodian_id`). `custodian_kind` is the discriminator and CHECK constraints make
   the facility-only columns NULL for vehicles and vice versa. Trade-off: some NULL columns, in exchange for 2
   fewer tables and simpler joins. The same idea merges manufacturers and carriers into `organizations`
   (a trigger checks that e.g. `shipments.carrier_id` really points at a carrier).

10. **How does gaps-and-islands find excursions?**
    Mark each reading out-of-range or not; start a new island when the previous reading was in range or the
    gap exceeds two intervals (LAG); a running `SUM()` of the start flags numbers the islands; `GROUP BY`
    island gives start, end, count and peak. Q4 shows the alternative ROW_NUMBER-difference method.

11. **Why partition `sensor_readings` by month, and what is partition pruning?**
    Queries almost always filter on time; the planner skips partitions whose bounds cannot match (W3 scanned
    only October). Old months can be detached or dropped instantly instead of a huge DELETE. The PK must
    include the partition key, hence `(sensor_id, read_at)`.

12. **B-tree vs BRIN - when would you choose each?**
    B-tree: exact/selective lookups and ordering (one sensor, latest reading) - large index. BRIN: stores
    min/max per block range, tiny (KBs vs MBs), great for huge append-only tables whose physical order follows
    the column (time). Useless if data is randomly ordered.

13. **How does row-level security work for a transporter?**
    Policy `transporter_own` on `shipments` is `USING (carrier_id = app_carrier_id())`, where the function maps
    `current_user` to `app_users`. Other tables' policies reference shipments, so a transporter sees only their
    legs, batches and handoffs. Views use `security_invoker = true` so RLS still applies; materialized views
    cannot have RLS, so only staff may read them.

14. **Your Random Forest gets F1 0.93 - isn't that suspicious?**
    Yes, and we say so: the label is computed from excursion minutes and `rf_full` sees those minutes (label
    leakage), so it mostly re-learns the rule. `rf_reduced` without exposure counts (F1 ~0.8, AUC ~0.98) shows
    what temperature shape and journey features alone can predict. Metrics are out-of-fold (5-fold CV).

15. **Where does the SQL rule beat Isolation Forest, and vice versa?**
    For regulatory excursions the rule is exact (precision ~0.92, recall 1.0 vs IF precision ~0.37). For
    "anything abnormal", the rule misses single-reading sensor glitches and in-range drifts by design (recall
    ~0.59) while IF catches glitches (recall 1.0) and half the drifts. Rule = compliance decision;
    ML = maintenance early warning.

### Eleven more, in case

16. **Difference between a function and a procedure in PostgreSQL?** Functions return values and run inside
    the caller's transaction (atomic); procedures are invoked with `CALL` and may `COMMIT`/`ROLLBACK`
    internally (`refresh_dashboards()`).
17. **Why `REFRESH MATERIALIZED VIEW CONCURRENTLY` needs a unique index?** It diffs old vs new contents
    row-by-row to avoid an exclusive lock; it needs a unique key to match rows.
18. **What does the EXCLUDE constraint on `excursions` do?** GiST exclusion `(sensor_id WITH =, tstzrange(start,end) WITH &&)`
    forbids overlapping excursions for the same sensor - something UNIQUE cannot express; `ON CONFLICT DO NOTHING`
    makes `flag_excursions()` idempotent.
19. **Why is `duration_minutes` a generated column?** It is derived from start/end; storing it manually could drift.
20. **What does `pg_trigger_depth()` do in your guard?** Returns how deeply nested the current trigger is;
    direct inserts into `ledger` run at depth 1 and are refused, inserts made by capture triggers run at depth 2.
21. **How do you trace a recall?** Recursive CTE from the exposed root lot down `parent_batch_id`, then join
    handoffs to list every facility that received any descendant (Q9).
22. **What is ROLLUP vs CUBE vs GROUPING SETS?** ROLLUP(a,b) = (a,b),(a),(); CUBE(a,b) adds (b); GROUPING SETS
    lists exactly the groupings you want. `GROUPING()` tells subtotal rows apart from real NULLs.
23. **Why is the ledger's payload JSONB?** One generic ledger seals rows of several tables; it is an immutable
    document copy that is hashed and compared, not queried relationally.
24. **How is the synthetic data realistic and reproducible?** Seeded RNGs (`random`, NumPy) drive a journey
    simulation (plant -> warehouse -> DC -> clinic, splits, delays) and AR(1) temperature series with daily cycles,
    plus injected excursions, glitches, drifts and outages recorded as ground truth.
25. **What would you change for production?** Per-custodian digital signatures on handoffs, TimescaleDB or
    continuous aggregates, streaming ingestion, scheduled `nightly_cold_chain_job()` via pg_cron, periodic
    anchoring, backups with PITR.
26. **Why only 15 tables?** Things that can be derived are not stored: which batches an excursion affected is a
   view (`v_excursion_batches`), quarantine history lives in the ledger, roles are a CHECK list, model metrics live
   in the report. Fewer tables, same results (the ML metrics and all tests are unchanged).
27. **How does your web front end stop a transporter from seeing another carrier's data?** The app connects as
    `cc_webapp` (no privileges, NOINHERIT) and runs each request as `SET ROLE <logged-in user>`, so PostgreSQL's
    own GRANTs and RLS policies filter the rows; the app's role check (HTTP 403) is only a second layer.
28. **Why validate in three places?** HTML5 gives instant feedback but can be bypassed; server validators give
    clear messages and reject forged values (e.g. a dropdown option that was never offered); database constraints
    and triggers are the final authority that no client can skip.
29. **How are SQL injection, XSS and CSRF prevented?** Parameterised queries only; Jinja2 auto-escaping plus a
    Content-Security-Policy; a random CSRF token in every form (POST without it -> HTTP 400) and SameSite cookies.

