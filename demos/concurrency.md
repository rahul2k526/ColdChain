# Transactions & concurrency demo

Automated version (prints a timeline of two real sessions):

```bash
cd python && python concurrency_demo.py
```

Manual version: open **two terminals** (Session A and Session B):

```bash
docker compose exec db psql -U postgres -d coldchain
```

Preparation (either terminal) - create a fresh demo batch sitting at its plant, and note two truck ids:

```sql
INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
SELECT 'DEMO-MANUAL-1', p.product_id, 100, current_date, current_date + 365
FROM products p WHERE p.class_code = 'FRIDGE' ORDER BY p.product_id LIMIT 1
RETURNING batch_id;                                              -- say 900

SELECT register_handoff(900, NULL,
       (SELECT f.custodian_id FROM custodians f JOIN products p ON p.manufacturer_id = f.org_id
        JOIN batches b ON b.product_id = p.product_id WHERE b.batch_id = 900),
       NULL, now() - interval '1 hour');

SELECT v.custodian_id FROM custodians v JOIN sensors s ON s.custodian_id = v.custodian_id
WHERE v.custodian_kind = 'vehicle' AND s.class_code = 'FRIDGE' ORDER BY 1 LIMIT 2;                -- say 31 and 32
SELECT current_custodian(900);                                   -- the plant, say 1
```

---

## 1. The race: naive "check, then insert" under READ COMMITTED

| Time | Session A | Session B |
|---|---|---|
| t1 | `BEGIN;` | `BEGIN;` |
| t2 | `SELECT current_custodian(900);` -> **1** (plant) | |
| t3 | | `SELECT current_custodian(900);` -> **1** (plant) |
| t4 | `INSERT INTO custody_handoffs (batch_id, from_custodian_id, to_custodian_id, handoff_at, recorded_by) VALUES (900, 1, 31, clock_timestamp(), 2);` | |
| t5 | | `INSERT INTO custody_handoffs (batch_id, from_custodian_id, to_custodian_id, handoff_at, recorded_by) VALUES (900, 1, 32, clock_timestamp(), 2);` -> **no wait, succeeds** |
| t6 | `COMMIT;` | `COMMIT;` |

```sql
SELECT handoff_id, from_custodian_id, to_custodian_id FROM custody_handoffs WHERE batch_id = 900;
-- two handoffs both FROM the plant: the same vials are now "on" two trucks.  Query 20 in 06_queries.sql flags it.
```

Why: in READ COMMITTED each statement sees the latest *committed* data. Both checks ran before either
insert committed, and the two inserts touch different rows, so nothing blocks. This is a **write-skew /
lost-update** anomaly: each transaction is correct alone, the interleaving is not. No UNIQUE constraint
can stop it (a batch may legitimately return to the same custodian later).

## 2. Fix #1 - pessimistic locking: `SELECT ... FOR UPDATE`

`register_handoff()` starts with `SELECT * FROM batches WHERE batch_id = p_batch_id FOR UPDATE;`
(use a new demo batch, e.g. 901, at plant 1):

| Time | Session A | Session B |
|---|---|---|
| t1 | `BEGIN;` | `BEGIN;` |
| t2 | `SELECT register_handoff(901, 1, 31);` -> handoff id (row lock on batch 901 taken) | |
| t3 | | `SELECT register_handoff(901, 1, 32);` -> **blocks** (waits for A's row lock) |
| t4 | `COMMIT;` | ...wakes up, re-reads: holder is now truck 31 -> `ERROR: custody chain violation: batch DEMO-… is held by Vehicle … (id 31), not by id 1` |
| t5 | | `ROLLBACK;` |

While B waits you can watch it from a third terminal:

```sql
SELECT pid, state, wait_event_type, wait_event, left(query, 60)
FROM pg_stat_activity WHERE datname = 'coldchain' AND state <> 'idle';
```

## 3. Fix #2 - optimistic: SERIALIZABLE isolation (Serializable Snapshot Isolation)

Same naive code as in (1), batch 902, but both sessions start with
`BEGIN ISOLATION LEVEL SERIALIZABLE;`

| Time | Session A | Session B |
|---|---|---|
| t1 | `BEGIN ISOLATION LEVEL SERIALIZABLE;` | `BEGIN ISOLATION LEVEL SERIALIZABLE;` |
| t2 | `SELECT to_custodian_id FROM custody_handoffs WHERE batch_id = 902 ORDER BY handoff_at DESC LIMIT 1;` -> 1 | |
| t3 | | same SELECT -> 1 |
| t4 | `INSERT … (902, 1, 31, …);` | |
| t5 | | `INSERT … (902, 1, 32, …);` |
| t6 | `COMMIT;` -> ok | |
| t7 | | `COMMIT;` (or already the INSERT at t5) -> `ERROR: could not serialize access due to read/write dependencies among transactions` (SQLSTATE **40001**) |

PostgreSQL tracked that each transaction read data the other one wrote (a dangerous rw-conflict cycle)
and aborted one. The application must **retry** on 40001; on retry B reads holder = 31 and refuses.

FOR UPDATE vs SERIALIZABLE: locking makes B *wait* (good when conflicts are frequent, as for one hot
batch); SSI never waits but aborts (good when conflicts are rare; needs retry logic everywhere).

## 4. Deadlock and how to avoid it

Two batches 903 and 904:

| Time | Session A | Session B |
|---|---|---|
| t1 | `BEGIN; SELECT * FROM batches WHERE batch_id = 903 FOR UPDATE;` | `BEGIN; SELECT * FROM batches WHERE batch_id = 904 FOR UPDATE;` |
| t2 | `SELECT * FROM batches WHERE batch_id = 904 FOR UPDATE;` -> waits for B | |
| t3 | | `SELECT * FROM batches WHERE batch_id = 903 FOR UPDATE;` -> waits for A -> **cycle** |
| t4 (after `deadlock_timeout` = 1 s) | gets the lock | `ERROR: deadlock detected` (SQLSTATE **40P01**), transaction aborted |

PostgreSQL's deadlock detector finds the cycle in the wait-for graph and kills one victim.

**Fix:** every transaction acquires its locks in one global order, e.g.

```sql
SELECT batch_id FROM batches WHERE batch_id IN (903, 904) ORDER BY batch_id FOR UPDATE;
```

Now B simply waits for A; no cycle is possible. `quarantine_batch()` locks a whole batch family this
way (`ORDER BY b.batch_id FOR UPDATE OF b`).

## 5. One more: concurrent ledger appends

Two transactions appending to the ledger at the same time could both read the same "last block" and
fork the chain. `ledger_before_insert()` takes `pg_advisory_xact_lock(...)` before reading the tip, so
appends are serialised (and `UNIQUE (prev_hash)` would reject a fork anyway).

## Expected output of `python concurrency_demo.py`

```
=== 1. RACE: naive check-then-insert, READ COMMITTED ===
  [  0.02s] Session A reads holder = 1 (plant 1) -> check passes
  [  0.03s] Session B reads holder = 1 (plant 1) -> check passes
  [  0.03s] Session A inserted handoff 2760: plant -> vehicle 31, COMMIT ok
  [  0.03s] Session B inserted handoff 2759: plant -> vehicle 32, COMMIT ok
      chain violations (Q20 check): 1  <-- CUSTODY FORKED

=== 2. FIX #1: register_handoff() = SELECT ... FOR UPDATE on the batch row ===
  [  0.05s] Session A got handoff 2762 after waiting 0.01s; holding the lock 2.0s before COMMIT
  [  0.34s] Session B calls register_handoff(batch, plant -> vehicle 32)
  [  2.05s] Session A COMMIT
  [  2.05s] Session B waited 1.71s, then REJECTED: ERROR:  custody chain violation: ... held by Vehicle ... (id 31), not by id 1
      chain violations (Q20 check): 0  (consistent)

=== 3. FIX #2: same naive logic, but SERIALIZABLE isolation (SSI) ===
  [  2.07s] Session A COMMIT ok
  [  2.07s] Session B SQLSTATE 40001 serialization_failure -> retry
  [  2.08s] Session B attempt 2: reads holder = 31
  [  2.08s] Session B holder is no longer the plant -> application aborts cleanly (no fork)

=== 4. DEADLOCK: two sessions lock two batches in opposite order ===
  [  3.11s] Session B SQLSTATE 40P01 deadlock_detected -> chosen as victim, rolled back
  ...
  [  4.13s] Session B locked both batches in id order [493, 494] after waiting 0.81s; working 1s
  -> no deadlock: Session B simply waited for Session A
```

The script finally removes its demo batches. Because their ledger blocks are the newest ones, deleting
that *tail* leaves a valid chain - a reminder that only external anchoring detects truncation of the end.
