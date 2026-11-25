#!/usr/bin/env python3
"""
concurrency_demo.py -- reproducible version of demos/concurrency.md.

Two real database sessions (threads) race on the same batch:

  1. RACE      naive "check-then-insert" under READ COMMITTED -> custody forks
  2. FIX #1    register_handoff() uses SELECT ... FOR UPDATE   -> 2nd session waits, then is rejected
  3. FIX #2    naive logic under SERIALIZABLE                   -> 2nd session gets 40001, retries, is rejected
  4. DEADLOCK  two sessions lock two batches in opposite order  -> 40P01, then fixed by ordered locking

  python concurrency_demo.py            # runs all scenarios, then removes the demo rows
  python concurrency_demo.py --keep     # keep the demo rows for inspection
"""
import argparse
import threading
import time

import psycopg2
from psycopg2 import errors
from psycopg2.extensions import ISOLATION_LEVEL_READ_COMMITTED, ISOLATION_LEVEL_SERIALIZABLE

from db import connect

T0 = time.time()
PRINT_LOCK = threading.Lock()


def say(who, msg):
    with PRINT_LOCK:
        print(f"  [{time.time() - T0:6.2f}s] {who:<9} {msg}", flush=True)


def session(isolation=ISOLATION_LEVEL_READ_COMMITTED):
    conn = connect()
    conn.set_session(isolation_level=isolation)
    return conn


def make_demo_batch(admin, tag):
    cur = admin.cursor()
    cur.execute("""SELECT p.product_id, f.custodian_id FROM products p
                   JOIN custodians f ON f.org_id = p.manufacturer_id AND f.facility_type = 'manufacturing_plant'
                   WHERE p.class_code = 'FRIDGE' ORDER BY p.product_id LIMIT 1""")
    product, plant = cur.fetchone()
    code = f"DEMO-{tag}-{int(time.time() * 1000) % 10_000_000:07d}"
    cur.execute("""INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
                   VALUES (%s, %s, 100, current_date, current_date + 365) RETURNING batch_id""", (code, product))
    batch = cur.fetchone()[0]
    cur.execute("SELECT register_handoff(%s, NULL, %s, NULL, now() - interval '1 hour')", (batch, plant))
    cur.execute("""SELECT v.custodian_id FROM custodians v JOIN sensors s ON s.custodian_id = v.custodian_id
                   WHERE v.custodian_kind = 'vehicle' AND s.class_code = 'FRIDGE' ORDER BY v.custodian_id LIMIT 2""")
    v1, v2 = [r[0] for r in cur.fetchall()]
    return batch, code, plant, v1, v2


def show_chain(admin, batch):
    cur = admin.cursor()
    cur.execute("""SELECT handoff_id, coalesce(custodian_name(from_custodian_id), 'PRODUCTION'),
                          custodian_name(to_custodian_id)
                   FROM custody_handoffs WHERE batch_id = %s ORDER BY handoff_at, handoff_id""", (batch,))
    for hid, frm, to in cur.fetchall():
        print(f"      handoff {hid}: {frm} -> {to}")
    cur.execute("""SELECT count(*) FROM (
                     SELECT from_custodian_id, lag(to_custodian_id) OVER (ORDER BY handoff_at, handoff_id) AS prev_to
                     FROM custody_handoffs WHERE batch_id = %s) x
                   WHERE prev_to IS NOT NULL AND from_custodian_id IS DISTINCT FROM prev_to""", (batch,))
    broken = cur.fetchone()[0]
    print(f"      chain violations (Q20 check): {broken}" + ("  <-- CUSTODY FORKED" if broken else "  (consistent)"))


# --------------------------------------------------------------------------
def scenario_race(admin, sys_user):
    print("\n=== 1. RACE: naive check-then-insert, READ COMMITTED ===")
    batch, code, plant, v1, v2 = make_demo_batch(admin, "RACE")
    print(f"  batch {code} is at the plant; two dispatchers hand it to two different trucks")
    barrier = threading.Barrier(2, timeout=10)

    def naive(name, vehicle):
        conn = session(ISOLATION_LEVEL_READ_COMMITTED)
        cur = conn.cursor()
        cur.execute("SELECT current_custodian(%s)", (batch,))
        holder = cur.fetchone()[0]
        say(name, f"reads holder = {holder} (plant {plant}) -> check passes")
        barrier.wait()                                   # both have checked before either writes
        cur.execute("""INSERT INTO custody_handoffs (batch_id, from_custodian_id, to_custodian_id,
                                                     handoff_at, recorded_by)
                       VALUES (%s, %s, %s, clock_timestamp(), %s) RETURNING handoff_id""",
                    (batch, holder, vehicle, sys_user))
        hid = cur.fetchone()[0]
        conn.commit()
        say(name, f"inserted handoff {hid}: plant -> vehicle {vehicle}, COMMIT ok")
        conn.close()

    ts = [threading.Thread(target=naive, args=("Session A", v1)),
          threading.Thread(target=naive, args=("Session B", v2))]
    [t.start() for t in ts]
    [t.join() for t in ts]
    show_chain(admin, batch)
    print("  -> both checks read the same committed state; neither write blocked the other (lost update / write skew)")


def scenario_for_update(admin):
    print("\n=== 2. FIX #1: register_handoff() = SELECT ... FOR UPDATE on the batch row ===")
    batch, code, plant, v1, v2 = make_demo_batch(admin, "LOCK")
    barrier = threading.Barrier(2, timeout=10)

    def worker(name, vehicle, delay, hold):
        conn = session(ISOLATION_LEVEL_READ_COMMITTED)
        cur = conn.cursor()
        barrier.wait()
        time.sleep(delay)
        t = time.time()
        try:
            say(name, f"calls register_handoff(batch, plant -> vehicle {vehicle})")
            cur.execute("SELECT register_handoff(%s, %s, %s)", (batch, plant, vehicle))
            say(name, f"got handoff {cur.fetchone()[0]} after waiting {time.time() - t:.2f}s; "
                      f"holding the lock {hold}s before COMMIT")
            time.sleep(hold)
            conn.commit()
            say(name, "COMMIT")
        except psycopg2.Error as e:
            conn.rollback()
            say(name, f"waited {time.time() - t:.2f}s, then REJECTED: {e.pgerror.splitlines()[0]}")
        conn.close()

    ts = [threading.Thread(target=worker, args=("Session A", v1, 0.0, 2.0)),
          threading.Thread(target=worker, args=("Session B", v2, 0.3, 0.0))]
    [t.start() for t in ts]
    [t.join() for t in ts]
    show_chain(admin, batch)


def scenario_serializable(admin, sys_user):
    print("\n=== 3. FIX #2: same naive logic, but SERIALIZABLE isolation (SSI) ===")
    batch, code, plant, v1, v2 = make_demo_batch(admin, "SSI")
    barrier = threading.Barrier(2, timeout=10)

    def naive_ssi(name, vehicle):
        for attempt in (1, 2):
            conn = session(ISOLATION_LEVEL_SERIALIZABLE)
            cur = conn.cursor()
            try:
                cur.execute("""SELECT to_custodian_id FROM custody_handoffs WHERE batch_id = %s
                               ORDER BY handoff_at DESC, handoff_id DESC LIMIT 1""", (batch,))
                holder = cur.fetchone()[0]
                say(name, f"attempt {attempt}: reads holder = {holder}")
                if holder != plant:
                    say(name, "holder is no longer the plant -> application aborts cleanly (no fork)")
                    conn.rollback()
                    return
                if attempt == 1:
                    barrier.wait()
                cur.execute("""INSERT INTO custody_handoffs (batch_id, from_custodian_id, to_custodian_id,
                                                             handoff_at, recorded_by)
                               VALUES (%s, %s, %s, clock_timestamp(), %s)""", (batch, holder, vehicle, sys_user))
                if name == "Session B":
                    time.sleep(0.5)                       # let A commit first
                conn.commit()
                say(name, "COMMIT ok")
                return
            except errors.SerializationFailure as e:
                conn.rollback()
                say(name, f"SQLSTATE 40001 serialization_failure -> retry ({e.pgerror.splitlines()[0][:70]}...)")
            finally:
                conn.close()

    ts = [threading.Thread(target=naive_ssi, args=("Session A", v1)),
          threading.Thread(target=naive_ssi, args=("Session B", v2))]
    [t.start() for t in ts]
    [t.join() for t in ts]
    show_chain(admin, batch)


def scenario_deadlock(admin):
    print("\n=== 4. DEADLOCK: two sessions lock two batches in opposite order ===")
    b1 = make_demo_batch(admin, "DL1")[0]
    b2 = make_demo_batch(admin, "DL2")[0]
    barrier = threading.Barrier(2, timeout=10)

    def locker(name, first, second, ordered=False, delay=0.0):
        conn = session()
        cur = conn.cursor()
        try:
            if ordered:
                time.sleep(delay)
                t = time.time()
                cur.execute("SELECT batch_id FROM batches WHERE batch_id IN (%s, %s) ORDER BY batch_id FOR UPDATE",
                            (first, second))
                say(name, f"locked both batches in id order {sorted([first, second])} "
                          f"after waiting {time.time() - t:.2f}s; working 1s")
                time.sleep(1.0)
            else:
                cur.execute("SELECT batch_id FROM batches WHERE batch_id = %s FOR UPDATE", (first,))
                say(name, f"locked batch {first}")
                barrier.wait()
                say(name, f"now wants batch {second} ...")
                cur.execute("SELECT batch_id FROM batches WHERE batch_id = %s FOR UPDATE", (second,))
                say(name, f"locked batch {second}")
            conn.commit()
            say(name, "COMMIT")
        except errors.DeadlockDetected as e:
            conn.rollback()
            say(name, f"SQLSTATE 40P01 deadlock_detected -> chosen as victim, rolled back")
        except threading.BrokenBarrierError:
            conn.rollback()
        finally:
            conn.close()

    ts = [threading.Thread(target=locker, args=("Session A", b1, b2)),
          threading.Thread(target=locker, args=("Session B", b2, b1))]
    [t.start() for t in ts]
    [t.join() for t in ts]
    print("  -> fix: every session locks rows in the same global order (ORDER BY batch_id FOR UPDATE)")
    ts = [threading.Thread(target=locker, args=("Session A", b1, b2, True, 0.0)),
          threading.Thread(target=locker, args=("Session B", b2, b1, True, 0.2))]
    [t.start() for t in ts]
    [t.join() for t in ts]
    print("  -> no deadlock: Session B simply waited for Session A")


def cleanup(first_block):
    """Remove the demo batches. Their ledger blocks are the newest ones, so cutting the TAIL keeps the
    chain valid -- which is exactly why external anchoring (anchor_ganache.py) matters.
    Runs in one transaction: if anything fails, the trigger changes are rolled back too."""
    tx = connect()
    try:
        _cleanup(tx)
        tx.commit()
    except Exception as e:                              # noqa: BLE001
        tx.rollback()
        print(f"\nCleanup skipped ({e.__class__.__name__}: {str(e).strip()[:120]}); demo rows kept.")
    finally:
        tx.close()


def _cleanup(admin):
    cur = admin.cursor()
    cur.execute("SELECT array_agg(batch_id) FROM batches WHERE batch_code LIKE 'DEMO-%'")
    ids = cur.fetchone()[0] or []
    if not ids:
        return
    cur.execute("SELECT min(block_no) FROM ledger WHERE event_type='CUSTODY_HANDOFF' "
                "AND (payload->>'batch_id')::int = ANY(%s)", (ids,))
    min_demo_block = cur.fetchone()[0]
    cur.execute("SELECT count(*) FROM ledger WHERE block_no >= %s AND NOT (event_type='CUSTODY_HANDOFF' "
                "AND (payload->>'batch_id')::int = ANY(%s))", (min_demo_block, ids))
    if cur.fetchone()[0]:
        print("  (other blocks were appended after the demo -- keeping demo rows to avoid breaking the chain)")
        return
    for stmt in ["ALTER TABLE custody_handoffs DISABLE TRIGGER handoffs_append_only",
                 "ALTER TABLE ledger DISABLE TRIGGER ledger_no_delete"]:
        cur.execute(stmt)
    cur.execute("DELETE FROM ledger WHERE block_no >= %s", (min_demo_block,))
    cur.execute("DELETE FROM custody_handoffs WHERE batch_id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM batches WHERE batch_id = ANY(%s)", (ids,))
    for stmt in ["ALTER TABLE custody_handoffs ENABLE TRIGGER handoffs_append_only",
                 "ALTER TABLE ledger ENABLE TRIGGER ledger_no_delete"]:
        cur.execute(stmt)
    cur.execute("SELECT is_valid, blocks_checked FROM verify_ledger()")
    ok, n = cur.fetchone()
    print(f"\nCleanup: removed {len(ids)} demo batches and their ledger tail; verify_ledger() valid={ok} ({n} blocks)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true", help="keep demo rows")
    args = ap.parse_args()
    admin = connect(autocommit=True)
    cur = admin.cursor()
    cur.execute("SELECT user_id FROM app_users WHERE username = 'system'")
    sys_user = cur.fetchone()[0]
    cur.execute("SELECT max(block_no) FROM ledger")
    first_block = cur.fetchone()[0] + 1
    cur.execute("SHOW deadlock_timeout")
    print(f"deadlock_timeout = {cur.fetchone()[0]}")

    scenario_race(admin, sys_user)
    scenario_for_update(admin)
    scenario_serializable(admin, sys_user)
    scenario_deadlock(admin)
    if not args.keep:
        cleanup(first_block)


if __name__ == "__main__":
    main()
