#!/usr/bin/env python3
"""
anchor_ganache.py -- OPTIONAL BONUS: anchor the ledger's Merkle root on a local
Ethereum chain (Ganache), so even a superuser who rewrites the WHOLE chain
(every block re-hashed) is caught: the root stored on-chain no longer matches.

How it works (no smart contract needed):
  1. compute the Merkle root of all ledger row_hashes (same algorithm as SQL)
  2. send a 0-ETH transaction from account[0] to itself whose `data` field
     is the 32-byte root
  3. append an 'ANCHOR' block to the ledger itself with payload
     {up_to_block, merkle_root, chain_id, tx_hash}
verify_ledger.py --rpc http://localhost:8545 later re-reads the transaction from
the chain and compares.

  docker compose --profile chain up -d ganache
  pip install web3
  python anchor_ganache.py                     # anchor now
  python anchor_ganache.py --dry-run           # compute + record root, no chain
"""
import argparse
import json

from db import connect
from verify_ledger import merkle_root


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", default="http://localhost:8545")
    ap.add_argument("--dry-run", action="store_true", help="do not talk to the chain")
    args = ap.parse_args()

    conn = connect()
    cur = conn.cursor()
    cur.execute("SELECT block_no, row_hash FROM ledger ORDER BY block_no")
    rows = cur.fetchall()
    up_to = rows[-1][0]
    root = merkle_root([h for _, h in rows])
    cur.execute("SELECT ledger_merkle_root(%s)", (up_to,))
    assert cur.fetchone()[0] == root, "Python and SQL Merkle roots differ"
    print(f"Merkle root of blocks 1..{up_to}: {root}")

    chain_id, tx_hash = None, None
    if not args.dry_run:
        from web3 import Web3
        w3 = Web3(Web3.HTTPProvider(args.rpc))
        if not w3.is_connected():
            raise SystemExit(f"Cannot reach {args.rpc}. Start it with: docker compose --profile chain up -d ganache")
        acct = w3.eth.accounts[0]
        tx = w3.eth.send_transaction({"from": acct, "to": acct, "value": 0, "data": "0x" + root})
        receipt = w3.eth.wait_for_transaction_receipt(tx)
        chain_id = w3.eth.chain_id
        tx_hash = receipt["transactionHash"].hex()
        if not tx_hash.startswith("0x"):
            tx_hash = "0x" + tx_hash
        print(f"Anchored in Ethereum block {receipt['blockNumber']} (chain {chain_id}), tx {tx_hash}")

    payload = json.dumps({"up_to_block": up_to, "merkle_root": root, "chain_id": chain_id, "tx_hash": tx_hash})
    # superuser insert: the ledger_a_guard trigger lets it through, ledger_hash_chain still links + hashes it
    cur.execute("""INSERT INTO ledger (event_type, entity_table, entity_id, payload, created_by,
                                       block_no, prev_hash, row_hash, created_at)
                   VALUES ('ANCHOR', 'ledger', %s, %s::jsonb, current_user, 0, repeat('0',64), repeat('0',64), now())
                   RETURNING block_no""", (up_to, payload))
    print(f"Recorded ANCHOR as ledger block {cur.fetchone()[0]}")
    conn.commit()


if __name__ == "__main__":
    main()
