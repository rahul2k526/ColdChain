-- =====================================================================
-- tests/test_ledger.sql  --  automated checks for the hash-chained ledger.
-- Everything runs inside one transaction that is ROLLED BACK at the end,
-- so the database is unchanged afterwards.
--   docker compose exec db psql -U postgres -d coldchain -f /sql/tests/test_ledger.sql
-- =====================================================================
\set ON_ERROR_STOP on
\pset pager off
SET search_path = coldchain, public;
BEGIN;

DO $$
BEGIN
  ASSERT (SELECT event_type FROM ledger WHERE block_no = 1) = 'GENESIS', 'genesis missing';
  ASSERT (SELECT prev_hash FROM ledger WHERE block_no = 1) = repeat('0', 64), 'genesis prev_hash wrong';
  ASSERT (SELECT is_valid FROM verify_ledger()), 'chain invalid at start';
  ASSERT NOT EXISTS (SELECT 1 FROM verify_ledger_all()), 'verify_ledger_all reports problems';
  ASSERT NOT EXISTS (SELECT 1 FROM audit_source_vs_ledger()), 'source tables differ from ledger';
  ASSERT (SELECT count(*) FROM custody_handoffs) = (SELECT count(*) FROM ledger WHERE event_type = 'CUSTODY_HANDOFF'),
         'not every handoff is sealed';
  ASSERT (SELECT count(*) FROM excursions) = (SELECT count(*) FROM ledger WHERE event_type = 'EXCURSION'),
         'not every excursion is sealed';
  RAISE NOTICE 'PASS L1: genesis ok, chain valid, every handoff/excursion has exactly one block';
END $$;

-- L2: hash formula is deterministic and matches stored values
DO $$
BEGIN
  ASSERT NOT EXISTS (
    SELECT 1 FROM ledger
    WHERE row_hash <> ledger_compute_hash(prev_hash, block_no, event_type, entity_table, entity_id,
                                          payload, created_at, created_by)), 'stored hash differs';
  ASSERT ledger_merkle_root() = ledger_merkle_root(), 'merkle root not deterministic';
  ASSERT ledger_merkle_root(1) = (SELECT row_hash FROM ledger WHERE block_no = 1), 'single-leaf root wrong';
  RAISE NOTICE 'PASS L2: every row_hash recomputes; Merkle root % ...', left(ledger_merkle_root(), 16);
END $$;

-- L3: append-only, even for a superuser (triggers fire for everyone)
DO $$
BEGIN
  BEGIN UPDATE ledger SET created_by = 'x' WHERE block_no = 2;
        RAISE EXCEPTION 'FAIL L3 update';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS L3: UPDATE blocked: %', SQLERRM; END;
  BEGIN DELETE FROM ledger WHERE block_no = 2;
        RAISE EXCEPTION 'FAIL L3 delete';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS L3: DELETE blocked'; END;
  BEGIN TRUNCATE ledger;
        RAISE EXCEPTION 'FAIL L3 truncate';
  EXCEPTION WHEN insufficient_privilege OR feature_not_supported THEN RAISE NOTICE 'PASS L3: TRUNCATE blocked'; END;
  BEGIN UPDATE custody_handoffs SET notes = 'x' WHERE handoff_id = 1;
        RAISE EXCEPTION 'FAIL L3 handoff update';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS L3: custody_handoffs is append-only too'; END;
END $$;

-- L4: atomicity -- a failed handoff leaves no block behind
DO $$
DECLARE n_before bigint := (SELECT count(*) FROM ledger);
BEGIN
  BEGIN
    PERFORM register_handoff((SELECT min(batch_id) FROM batches WHERE status = 'consumed'), 1, 2);
    RAISE EXCEPTION 'FAIL L4';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  ASSERT (SELECT count(*) FROM ledger) = n_before, 'rejected handoff left a block';
  RAISE NOTICE 'PASS L4: rejected handoff (consumed batch) wrote no ledger block';
END $$;

-- L5: a new event is linked to the previous tip
DO $$
DECLARE tip text := (SELECT row_hash FROM ledger ORDER BY block_no DESC LIMIT 1);
        b int; holder int; dest int;
BEGIN
  SELECT x.batch_id, current_custodian(x.batch_id) INTO b, holder
  FROM batches x JOIN products p USING (product_id)
  WHERE x.status = 'active' AND p.class_code = 'FRIDGE' ORDER BY x.batch_id LIMIT 1;
  SELECT s.custodian_id INTO dest FROM sensors s JOIN custodians f ON f.custodian_id = s.custodian_id
  WHERE s.class_code = 'FRIDGE' AND f.facility_type = 'warehouse' AND s.custodian_id <> holder LIMIT 1;
  PERFORM register_handoff(b, holder, dest, NULL, now(), true, 'ledger test', NULL);
  ASSERT (SELECT prev_hash FROM ledger ORDER BY block_no DESC LIMIT 1) = tip, 'new block not linked to tip';
  ASSERT (SELECT is_valid FROM verify_ledger()), 'chain invalid after append';
  RAISE NOTICE 'PASS L5: new block links to previous tip and the chain stays valid';
END $$;

-- L6: quarantine and release are sealed in the ledger (history kept there, not in a table)
DO $$
DECLARE b int; n0 bigint := (SELECT count(*) FROM ledger);
BEGIN
  SELECT batch_id INTO b FROM batches WHERE status = 'active' ORDER BY batch_id LIMIT 1;
  PERFORM quarantine_batch(b, 'ledger test quarantine', NULL, false);
  ASSERT (SELECT status FROM batches WHERE batch_id = b) = 'quarantined', 'not quarantined';
  PERFORM release_quarantine(b, 'ledger test release');
  ASSERT (SELECT quarantined_at FROM batches WHERE batch_id = b) IS NULL, 'not released';
  ASSERT (SELECT array_agg(event_type ORDER BY block_no) FROM ledger WHERE block_no > n0)
         = ARRAY['QUARANTINE','QUARANTINE_RELEASE'], 'quarantine events not sealed';
  RAISE NOTICE 'PASS L6: quarantine + release produced QUARANTINE and QUARANTINE_RELEASE blocks';
END $$;

-- L7: tampering is detected (triggers disabled inside this rolled-back transaction)
ALTER TABLE ledger DISABLE TRIGGER ledger_no_update;
UPDATE ledger SET payload = payload || '{"notes": "forged"}' WHERE block_no = 10;
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM verify_ledger();
  ASSERT NOT r.is_valid AND r.first_broken_block = 10, 'tampering of block 10 not pinpointed';
  RAISE NOTICE 'PASS L7: edited block 10 detected: %', r.problem;
END $$;
UPDATE ledger SET row_hash = ledger_compute_hash(prev_hash, block_no, event_type, entity_table, entity_id,
                                                 payload, created_at, created_by) WHERE block_no = 10;
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM verify_ledger();
  ASSERT NOT r.is_valid AND r.first_broken_block = 11, 're-hashed tampering not detected at block 11';
  RAISE NOTICE 'PASS L7: edited+re-hashed block 10 detected at block 11: %', r.problem;
END $$;

ROLLBACK;
\echo 'All ledger tests passed (transaction rolled back, database unchanged).'
