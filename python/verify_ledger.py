#!/usr/bin/env python3
"""
verify_ledger.py -- independent, out-of-database verification of the ledger.

Re-implements the SQL hash formula in Python (so a compromised database
function cannot "lie"), walks the chain, recomputes the Merkle root and,
optionally, checks anchored roots against a Ganache/Ethereum node.

  python verify_ledger.py                       # chain + merkle + source audit
  python verify_ledger.py --rpc http://localhost:8545   # also check on-chain anchors

Exit code 0 = intact, 1 = tampering detected.
"""
import argparse
import hashlib
import sys
from datetime import timezone

from db import connect

GENESIS_PREV = "0" * 64


def block_hash(prev_hash, block_no, event_type, entity_table, entity_id, payload_text, created_at, created_by):
    ts = created_at.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    msg = "|".join([prev_hash, str(block_no), event_type, entity_table, str(entity_id), payload_text, ts, created_by])
    return hashlib.sha256(msg.encode("utf-8")).hexdigest()


def merkle_root(leaves):
    level = list(leaves)
    if not level:
        return None
    while len(level) > 1:
        nxt = []
        for i in range(0, len(level), 2):
            left = level[i]
            right = level[i + 1] if i + 1 < len(level) else level[i]
            nxt.append(hashlib.sha256((left + right).encode("ascii")).hexdigest())
        level = nxt
    return level[0]


def verify_chain(rows):
    """rows: (block_no, prev_hash, row_hash, event_type, entity_table, entity_id, payload_text, created_at, created_by)"""
    problems = []
    expected_no, prev = 1, GENESIS_PREV
    for (block_no, prev_hash, row_hash, ev, tbl, eid, payload, created_at, created_by) in rows:
        if block_no != expected_no:
            problems.append((expected_no, f"block(s) {expected_no}..{block_no - 1} missing (deleted)"))
        if prev_hash != prev:
            problems.append((block_no, "prev_hash does not match previous block's row_hash (link broken)"))
        calc = block_hash(prev_hash, block_no, ev, tbl, eid, payload, created_at, created_by)
        if calc != row_hash:
            problems.append((block_no, f"content modified: stored {row_hash[:16]}… recomputed {calc[:16]}…"))
        prev, expected_no = row_hash, block_no + 1
    return problems


def check_anchors(cur, leaves_by_block, rpc):
    cur.execute("""SELECT block_no, (payload->>'up_to_block')::bigint, payload->>'merkle_root', payload->>'tx_hash'
                   FROM ledger WHERE event_type = 'ANCHOR' ORDER BY block_no""")
    anchors = cur.fetchall()
    if not anchors:
        print("Anchors: none recorded (optional bonus: run anchor_ganache.py)")
        return True
    w3 = None
    if rpc:
        try:
            from web3 import Web3
            w3 = Web3(Web3.HTTPProvider(rpc))
            if not w3.is_connected():
                print(f"  ! cannot reach {rpc}; checking anchors against the DB copy only")
                w3 = None
        except ImportError:
            print("  ! web3 not installed; checking anchors against the DB copy only")
    ok = True
    for anchor_id, up_to, stored_root, tx_hash in anchors:
        leaves = [h for b, h in leaves_by_block if b <= up_to]
        now_root = merkle_root(leaves)
        onchain = None
        if w3 and tx_hash:
            tx = w3.eth.get_transaction(tx_hash)
            data = tx["input"].hex() if hasattr(tx["input"], "hex") else str(tx["input"])
            onchain = data.removeprefix("0x")[:64]
        reference = onchain or stored_root
        status = "OK" if now_root == reference else "MISMATCH"
        ok &= status == "OK"
        src = "on-chain" if onchain else "db copy"
        print(f"  anchor block {anchor_id} (blocks 1..{up_to}): recomputed {now_root[:16]}… vs {src} {reference[:16]}… -> {status}")
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", help="Ganache/Ethereum JSON-RPC URL to check anchors on-chain")
    args = ap.parse_args()

    conn = connect()
    cur = conn.cursor()
    cur.execute("""SELECT block_no, prev_hash, row_hash, event_type, entity_table, entity_id,
                          payload::text, created_at, created_by
                   FROM ledger ORDER BY block_no""")
    rows = cur.fetchall()
    print(f"Ledger blocks: {len(rows)}")

    problems = verify_chain(rows)
    if problems:
        print(f"CHAIN BROKEN -- first problem at block {problems[0][0]}: {problems[0][1]}")
        for b, p in problems[1:10]:
            print(f"   also block {b}: {p}")
    else:
        print("Chain: OK (every block re-hashed in Python matches, all links intact)")

    cur.execute("SELECT * FROM verify_ledger()")
    sql_valid, n, first_bad, msg, *_ = cur.fetchone()
    print(f"SQL verify_ledger(): valid={sql_valid}, first_broken_block={first_bad}, {msg}")

    leaves_by_block = [(r[0], r[2]) for r in rows]
    py_root = merkle_root([h for _, h in leaves_by_block])
    cur.execute("SELECT ledger_merkle_root()")
    sql_root = cur.fetchone()[0]
    print(f"Merkle root: python {py_root[:24]}…  sql {sql_root[:24]}…  -> {'match' if py_root == sql_root else 'DIFFER'}")

    cur.execute("SELECT * FROM audit_source_vs_ledger() LIMIT 10")
    src = cur.fetchall()
    if src:
        print(f"SOURCE TABLES TAMPERED: {len(src)} row(s) differ from what was sealed, e.g.")
        for block_no, tbl, eid, prob in src[:5]:
            print(f"   block {block_no}: {tbl} id {eid}: {prob}")
    else:
        print("Source audit: custody_handoffs and excursions match their sealed ledger payloads")

    anchors_ok = check_anchors(cur, leaves_by_block, args.rpc)
    intact = not problems and sql_valid and not src and anchors_ok and py_root == sql_root
    print("\nRESULT:", "INTACT" if intact else "TAMPERING DETECTED")
    sys.exit(0 if intact else 1)


if __name__ == "__main__":
    main()
