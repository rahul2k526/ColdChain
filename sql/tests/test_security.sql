-- =====================================================================
-- tests/test_security.sql  --  automated checks for GRANTs and RLS.
-- Run as superuser after the data load:
--   docker compose exec db psql -U postgres -d coldchain -f /sql/tests/test_security.sql
-- Each test prints "PASS ..." or aborts with an assertion error.
-- =====================================================================
\set ON_ERROR_STOP on
\pset pager off
SET search_path = coldchain, public;
SET client_min_messages = notice;

-- facts captured as superuser, readable later via current_setting()
SELECT set_config('cctest.total_batches', (SELECT count(*) FROM batches)::text, false),
       set_config('cctest.swift',  (SELECT org_id FROM organizations WHERE name LIKE 'SwiftCold%')::text, false),
       set_config('cctest.frost',  (SELECT org_id FROM organizations WHERE name LIKE 'FrostLine%')::text, false),
       set_config('cctest.aurora', (SELECT org_id FROM organizations WHERE name LIKE 'Aurora%')::text, false),
       set_config('cctest.foreign_product',
                  (SELECT min(product_id) FROM products p JOIN organizations m ON m.org_id = p.manufacturer_id
                   WHERE m.name NOT LIKE 'Aurora%')::text, false),
       set_config('cctest.frost_batch',
                  (SELECT min(sb.batch_id) FROM shipment_batches sb JOIN shipments s USING (shipment_id)
                   WHERE s.carrier_id = (SELECT org_id FROM organizations WHERE name LIKE 'FrostLine%')
                     AND sb.batch_id NOT IN (SELECT sb2.batch_id FROM shipment_batches sb2 JOIN shipments s2 USING (shipment_id)
                                             WHERE s2.carrier_id = (SELECT org_id FROM organizations WHERE name LIKE 'SwiftCold%'))
                  )::text, false) \gset

-- ================================ TRANSPORTER ===============================
SET ROLE trans_swiftcold;

DO $$
DECLARE n int; c int;
BEGIN
  SELECT count(*), count(DISTINCT carrier_id) INTO n, c FROM shipments;
  ASSERT n > 0 AND c = 1, 'transporter should see only one carrier';
  ASSERT (SELECT bool_and(carrier_id = current_setting('cctest.swift')::int) FROM shipments), 'foreign shipment visible';
  RAISE NOTICE 'PASS T1: trans_swiftcold sees % shipments, all of them SwiftCold''s', n;
END $$;

DO $$
BEGIN
  ASSERT (SELECT count(*) FROM shipments WHERE carrier_id = current_setting('cctest.frost')::int) = 0,
         'FrostLine shipments leaked';
  ASSERT (SELECT count(*) FROM shipment_legs l
          WHERE NOT EXISTS (SELECT 1 FROM shipments s WHERE s.shipment_id = l.shipment_id)) = 0, 'orphan legs visible';
  RAISE NOTICE 'PASS T2: FrostLine shipments and their legs are invisible (RLS filters, no error)';
END $$;

DO $$
DECLARE visible int := (SELECT count(*) FROM batches);
BEGIN
  ASSERT visible > 0 AND visible < current_setting('cctest.total_batches')::int, 'batch RLS not applied';
  ASSERT (SELECT count(*) FROM v_batch_current_status) = visible, 'view bypassed RLS';
  RAISE NOTICE 'PASS T3: sees % of % batches; security_invoker view returns the same subset',
    visible, current_setting('cctest.total_batches');
END $$;

DO $$
BEGIN
  BEGIN
    PERFORM count(*) FROM sensor_readings;
    RAISE EXCEPTION 'FAIL T4: transporter read sensor_readings';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T4: sensor_readings -> permission denied';
  END;
  BEGIN
    PERFORM count(*) FROM mv_facility_compliance;
    RAISE EXCEPTION 'FAIL T4: transporter read a materialized view';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T4: materialized view (no RLS) -> permission denied';
  END;
END $$;

DO $$
BEGIN
  BEGIN
    PERFORM 1 FROM ledger LIMIT 1;
    RAISE EXCEPTION 'FAIL T5: transporter can read ledger';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T5: ledger is not readable by transporters';
  END;
  BEGIN
    INSERT INTO ledger (event_type, entity_table, entity_id, payload, created_by, block_no, prev_hash, row_hash, created_at)
    VALUES ('CUSTODY_HANDOFF', 'custody_handoffs', -1, '{"forged": true}', 'trans_swiftcold', 0, repeat('0',64), repeat('0',64), now());
    RAISE EXCEPTION 'FAIL T5: forged ledger block accepted';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T5: direct INSERT INTO ledger rejected (only triggers may append)';
  END;
END $$;

DO $$
BEGIN
  PERFORM register_handoff(current_setting('cctest.frost_batch')::int, 1, 2);
  RAISE EXCEPTION 'FAIL T6: handoff of a foreign batch accepted';
EXCEPTION WHEN no_data_found THEN
  RAISE NOTICE 'PASS T6: register_handoff() on a FrostLine-only batch -> "not found or not visible"';
END $$;

RESET ROLE;

-- ================================ MANUFACTURER ==============================
SET ROLE mfr_aurora;

DO $$
BEGIN
  ASSERT (SELECT count(*) FROM batches) > 0, 'manufacturer sees no batches';
  ASSERT (SELECT bool_and(p.manufacturer_id = current_setting('cctest.aurora')::int)
          FROM batches b JOIN products p USING (product_id)), 'foreign batches visible';
  RAISE NOTICE 'PASS T7: mfr_aurora sees only Aurora batches (% rows)', (SELECT count(*) FROM batches);
END $$;

DO $$
BEGIN
  INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
  VALUES ('FAKE-0001', current_setting('cctest.foreign_product')::int, 100, DATE '2026-11-01', DATE '2027-11-01');
  RAISE EXCEPTION 'FAIL T8: created a batch for another manufacturer''s product';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'PASS T8: INSERT of a competitor''s batch -> "new row violates row-level security policy"';
END $$;

RESET ROLE;

-- ================================ INSPECTOR / ADMIN =========================
SET ROLE insp_ravi;
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM batches) = current_setting('cctest.total_batches')::int, 'inspector misses rows';
  ASSERT (SELECT count(*) FROM mv_facility_compliance) > 0, 'inspector cannot read dashboards';
  ASSERT (SELECT is_valid FROM verify_ledger()), 'ledger invalid';
  RAISE NOTICE 'PASS T9: inspector sees all % batches, dashboards and verify_ledger()',
    current_setting('cctest.total_batches');
  BEGIN
    UPDATE ledger SET created_by = 'x' WHERE block_no = 1;
    RAISE EXCEPTION 'FAIL T9: inspector modified ledger';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T9: inspector UPDATE ledger -> permission denied';
  END;
END $$;
RESET ROLE;

SET ROLE admin_asha;
DO $$
BEGIN
  BEGIN
    DELETE FROM ledger WHERE block_no = 2;
    RAISE EXCEPTION 'FAIL T10: admin deleted a ledger block';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T10: even admin cannot DELETE from ledger';
  END;
  BEGIN
    UPDATE custody_handoffs SET notes = 'edited' WHERE handoff_id = 1;
    RAISE EXCEPTION 'FAIL T10: admin edited a handoff';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS T10: even admin cannot UPDATE custody_handoffs (append-only)';
  END;
END $$;
RESET ROLE;

-- ===================== END-TO-END: transporter records a real handoff ========
-- Setup as superuser (inside a transaction that is rolled back at the end):
-- a new SwiftCold shipment for a batch currently held at a warehouse/DC.
BEGIN;
DO $$
DECLARE
  v_batch int; v_fac int; v_cls text; v_veh int; v_dest int; v_ship int; v_leg int;
BEGIN
  SELECT b.batch_id, cur.to_custodian_id, p.class_code INTO v_batch, v_fac, v_cls
  FROM batches b JOIN products p USING (product_id)
  CROSS JOIN LATERAL (SELECT h.to_custodian_id FROM custody_handoffs h WHERE h.batch_id = b.batch_id
                      ORDER BY h.handoff_at DESC, h.handoff_id DESC LIMIT 1) cur
  JOIN custodians f ON f.custodian_id = cur.to_custodian_id
  WHERE b.status = 'active' AND f.facility_type IN ('warehouse','distribution_center','manufacturing_plant')
  ORDER BY b.batch_id LIMIT 1;
  ASSERT v_batch IS NOT NULL, 'no active batch available for the end-to-end test';

  SELECT v.custodian_id INTO v_veh FROM custodians v JOIN sensors s ON s.custodian_id = v.custodian_id
  WHERE v.custodian_kind = 'vehicle' AND v.org_id = current_setting('cctest.swift')::int
    AND s.class_code = v_cls LIMIT 1;
  SELECT f.custodian_id INTO v_dest FROM custodians f JOIN sensors s ON s.custodian_id = f.custodian_id
  WHERE f.facility_type = 'hospital' AND s.class_code = v_cls LIMIT 1;

  INSERT INTO shipments (shipment_code, carrier_id, origin_facility_id, destination_facility_id,
                         planned_departure, planned_arrival, created_by)
  VALUES ('SHP-TEST-0001', current_setting('cctest.swift')::int, v_fac, v_dest, now(), now() + interval '1 day',
          (SELECT user_id FROM app_users WHERE username = 'admin_asha'))
  RETURNING shipment_id INTO v_ship;
  INSERT INTO shipment_batches VALUES (v_ship, v_batch);
  INSERT INTO shipment_legs (shipment_id, leg_no, from_facility_id, to_facility_id, vehicle_id)
  VALUES (v_ship, 1, v_fac, v_dest, v_veh) RETURNING leg_id INTO v_leg;

  PERFORM set_config('cctest.e2e', format('%s,%s,%s,%s', v_batch, v_fac, v_veh, v_leg), true);
END $$;

SET LOCAL ROLE trans_swiftcold;
DO $$
DECLARE
  a int[] := string_to_array(current_setting('cctest.e2e'), ',')::int[];
  v_id bigint;
BEGIN
  BEGIN   -- wrong sender: chain validation must refuse
    PERFORM register_handoff(a[1], a[3], a[2], a[4]);
    RAISE EXCEPTION 'FAIL T11: handoff from a non-holder accepted';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS T11: handoff from a custodian that does not hold the batch -> rejected';
  END;
  v_id := register_handoff(a[1], a[2], a[3], a[4]);
  ASSERT (SELECT status FROM batches WHERE batch_id = a[1]) = 'in_transit', 'status not updated';
  RAISE NOTICE 'PASS T12: trans_swiftcold recorded handoff % (warehouse -> own truck), batch now in_transit', v_id;
END $$;
RESET ROLE;

DO $$
DECLARE r ledger%ROWTYPE;
BEGIN
  SELECT * INTO r FROM ledger ORDER BY block_no DESC LIMIT 1;
  ASSERT r.event_type = 'CUSTODY_HANDOFF' AND r.created_by = 'trans_swiftcold', 'ledger block missing';
  ASSERT (SELECT is_valid FROM verify_ledger()), 'chain broken after new block';
  RAISE NOTICE 'PASS T13: block % sealed by %, chain still valid', r.block_no, r.created_by;
END $$;
ROLLBACK;

\echo 'All security tests passed.'
