# Tamper demo (ledger = "blockchain inside PostgreSQL")

Three ways to run it, from quickest to most hands-on.

## A. One script (recommended for the viva)

```bash
docker compose exec db psql -U postgres -d coldchain -f /demos/tamper_demo.sql
```

The script runs in one transaction and rolls back at the end, so it can be repeated. What it shows:

| Step | Action | What you see |
|---|---|---|
| 1 | `register_handoff()` twice (warehouse -> truck -> hospital) | two new `CUSTODY_HANDOFF` blocks appear in `v_ledger_feed`, each with its hash |
| 2 | `SELECT * FROM verify_ledger();` | `is_valid = t`, `OK: chain intact` |
| 3 | plain `UPDATE ledger …` / `DELETE FROM ledger …` | `ERROR: ledger is append-only: UPDATE is not allowed (block N)` |
| 4 | superuser: `ALTER TABLE ledger DISABLE TRIGGER ledger_no_update; UPDATE ledger SET payload = … WHERE block_no = N;` | the update now succeeds - the insider rewrote history |
| 5 | `verify_ledger()` | `is_valid = f`, `first_broken_block = N`, `row_hash does not match recomputed hash (block content modified)` plus stored vs recomputed hash |
| 6 | attacker also recomputes `row_hash` of block N | `first_broken_block = N+1`, `prev_hash does not match row_hash of previous block (chain link broken)` |
| 7 | `audit_source_vs_ledger()` | the source row in `custody_handoffs` no longer equals the sealed payload |

Actual output from a test run (hashes will differ on your machine):

```
##### STEP 2: verify_ledger() -> chain intact #####
 is_valid | blocks_checked | first_broken_block |     problem      | stored_hash
----------+----------------+--------------------+------------------+------------------
 t        |           2968 |                    | OK: chain intact | 4d68948f47d8e033…

##### STEP 3: a normal UPDATE/DELETE is refused by the append-only triggers #####
ERROR:  ledger is append-only: UPDATE is not allowed (block 2967)
ERROR:  ledger is append-only: DELETE is not allowed (block 2967)

##### STEP 5: verify_ledger() pinpoints the edited block #####
 is_valid | blocks_checked | first_broken_block |                             problem
----------+----------------+--------------------+------------------------------------------------------------------
 f        |           2967 |               2967 | row_hash does not match recomputed hash (block content modified)

##### STEP 6: smarter attacker also recomputes that block's row_hash #####
 f        |           2968 |               2968 | prev_hash does not match row_hash of previous block (chain link broken)

##### STEP 7: the source row and the sealed copy disagree too #####
 block_no |   entity_table   | entity_id |                problem
----------+------------------+-----------+----------------------------------------
     2967 | custody_handoffs |      2779 | source row differs from sealed payload
```

## B. Generator tamper scenarios (persist until undone)

```bash
cd python
python generate_data.py --tamper edit_payload      # edit one sealed block
python verify_ledger.py                            # -> TAMPERING DETECTED, first problem at block N
python generate_data.py --untamper

python generate_data.py --tamper edit_and_rehash   # edit + recompute its hash -> detected at N+1
python generate_data.py --tamper delete_block      # delete a block -> "block(s) N..N missing"
python generate_data.py --tamper edit_source       # change custody_handoffs only -> audit_source_vs_ledger()
python generate_data.py --untamper                 # always undo before the next scenario
```

`verify_ledger.py` re-implements the hash in Python, so a tampered SQL function could not hide the attack.

## C. Manual psql session

```sql
-- 1. insert handoffs (any active batch; ids from your data)
SELECT batch_id, current_custodian(batch_id) FROM batches WHERE status = 'active' LIMIT 1;
SELECT register_handoff(<batch>, <holder>, <fridge_truck_id>);
SELECT * FROM verify_ledger();                                   -- OK

-- 2. tamper as superuser
ALTER TABLE ledger DISABLE TRIGGER ledger_no_update;
UPDATE ledger SET payload = jsonb_set(payload, '{condition_ok}', 'true') WHERE block_no = 100;
ALTER TABLE ledger ENABLE TRIGGER ledger_no_update;

-- 3. detect
SELECT * FROM verify_ledger();          -- first_broken_block = 100
SELECT * FROM verify_ledger_all();      -- every problem
```

Note: `SET session_replication_role = replica;` also disables ordinary triggers - another superuser bypass the
hash chain catches the same way.

## D. The limit of a hash chain, and the fix (bonus, Ganache)

A superuser who edits block N **and re-hashes every later block** produces a chain that is internally
consistent: `verify_ledger()` says OK. Only something stored **outside** the database can catch this.

```bash
docker compose --profile chain up -d ganache
pip install web3
python anchor_ganache.py                         # Merkle root -> Ethereum tx data + ANCHOR block in the ledger
python verify_ledger.py --rpc http://localhost:8545
```

Test run after rewriting the whole chain from block 500 onwards:

```
Chain: OK (every block re-hashed in Python matches, all links intact)
SQL verify_ledger(): valid=True, first_broken_block=None, OK: chain intact
SOURCE TABLES TAMPERED: 1 row(s) differ from what was sealed
  anchor block 2967 (blocks 1..2966): recomputed 77cd06161b4f0ec9… vs on-chain 1938b7e58c66489f… -> MISMATCH
RESULT: TAMPERING DETECTED
```

Same idea in production: periodically publish the root somewhere the DBA cannot write (public chain,
regulator's server, signed e-mail, RFC 3161 timestamp authority).
