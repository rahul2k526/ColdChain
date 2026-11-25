-- =====================================================================
-- demos/tamper_demo.sql  --  end-to-end tamper demonstration (run as superuser)
--   docker compose exec db psql -U postgres -d coldchain -f /demos/tamper_demo.sql
-- Runs in ONE transaction that is rolled back at the end, so you can
-- repeat it as often as you like. Remove the final ROLLBACK to keep it.
-- =====================================================================
\pset pager off
\set ON_ERROR_ROLLBACK on
\set ON_ERROR_STOP off
SET search_path = coldchain, public;
BEGIN;

\echo ''
\echo '##### STEP 1: record two new custody handoffs (normal business) #####'
-- pick an active FRIDGE batch held at a facility, and a FRIDGE truck
SELECT b.batch_id AS demo_batch, current_custodian(b.batch_id) AS demo_holder,
       (SELECT v.custodian_id FROM custodians v JOIN sensors s ON s.custodian_id = v.custodian_id
        WHERE v.custodian_kind = 'vehicle' AND s.class_code = 'FRIDGE' ORDER BY 1 LIMIT 1) AS demo_truck,
       (SELECT f.custodian_id FROM custodians f WHERE f.facility_type = 'hospital' ORDER BY 1 LIMIT 1) AS demo_dest
FROM batches b JOIN products p USING (product_id)
WHERE b.status = 'active' AND p.class_code = 'FRIDGE'
ORDER BY b.batch_id LIMIT 1 \gset

SELECT register_handoff(:demo_batch, :demo_holder, :demo_truck, NULL, now(),
                        true, 'tamper demo: loaded onto truck') AS handoff_1;
SELECT register_handoff(:demo_batch, :demo_truck, :demo_dest, NULL, now() + interval '5 hours',
                        false, 'tamper demo: carton damp on arrival') AS handoff_2;

SELECT block_no, event_type, summary, hash_prefix FROM v_ledger_feed ORDER BY block_no DESC LIMIT 3;
SELECT max(block_no) - 1 AS target_block FROM ledger \gset

\echo ''
\echo '##### STEP 2: verify_ledger() -> chain intact #####'
SELECT * FROM verify_ledger();

\echo ''
\echo '##### STEP 3: a normal UPDATE/DELETE is refused by the append-only triggers #####'
UPDATE ledger SET payload = payload || '{"condition_ok": true}' WHERE block_no = :target_block;
DELETE FROM ledger WHERE block_no = :target_block;

\echo ''
\echo '##### STEP 4: an insider with SUPERUSER rights disables the trigger and rewrites history #####'
\echo '#####         (hides that the batch went to the truck -> pretends it went somewhere else)   #####'
ALTER TABLE ledger DISABLE TRIGGER ledger_no_update;
UPDATE ledger
   SET payload = jsonb_set(payload, '{notes}', '"loaded onto a DIFFERENT truck"')
 WHERE block_no = :target_block;
ALTER TABLE ledger ENABLE TRIGGER ledger_no_update;
SELECT block_no, payload->>'notes' AS notes_now FROM ledger WHERE block_no = :target_block;

\echo ''
\echo '##### STEP 5: verify_ledger() pinpoints the edited block #####'
SELECT * FROM verify_ledger();

\echo ''
\echo '##### STEP 6: smarter attacker also recomputes that block''s row_hash #####'
ALTER TABLE ledger DISABLE TRIGGER ledger_no_update;
UPDATE ledger
   SET row_hash = ledger_compute_hash(prev_hash, block_no, event_type, entity_table, entity_id,
                                      payload, created_at, created_by)
 WHERE block_no = :target_block;
ALTER TABLE ledger ENABLE TRIGGER ledger_no_update;
\echo '-> the edited block now looks self-consistent, but the NEXT block still stores the old hash:'
SELECT * FROM verify_ledger();
SELECT * FROM verify_ledger_all();

\echo ''
\echo '##### STEP 7: the source row and the sealed copy disagree too #####'
SELECT * FROM audit_source_vs_ledger();

\echo ''
\echo '##### To forge successfully the attacker must re-hash EVERY later block.            #####'
\echo '##### That is why the Merkle root is anchored outside the database (anchor_ganache.py). #####'
SELECT ledger_merkle_root() AS merkle_root_now;

ROLLBACK;
\echo ''
\echo '##### Rolled back. Chain after the demo: #####'
SELECT * FROM verify_ledger();
