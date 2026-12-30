-- tests/test_sensor_simulator.sql -- who may add readings, and how the rules react. Everything is rolled back.
--   docker compose exec db psql -U postgres -d coldchain -f /sql/tests/test_sensor_simulator.sql
\set ON_ERROR_STOP on
SET client_min_messages = notice;
SET search_path = coldchain, public;
BEGIN;
DO $$
DECLARE
  v_prod int; v_plant int; v_truck int; v_truck2 int; v_hosp int; v_allow int; b int; b2 int; b3 int; h bigint;
  s jsonb; n int; t timestamptz; u text; blocked boolean; before bigint; led bigint;
BEGIN
  -- a fridge product of mfr_aurora, its plant, one SwiftCold and one FrostLine truck, and a hospital
  SELECT p.product_id, c.custodian_id, p.max_excursion_minutes INTO v_prod, v_plant, v_allow
  FROM app_users a JOIN products p ON p.manufacturer_id = a.org_id AND p.class_code = 'FRIDGE'
  JOIN custodians c ON c.org_id = a.org_id AND c.facility_type = 'manufacturing_plant'
  WHERE a.username = 'mfr_aurora' AND p.max_excursion_minutes BETWEEN 46 AND 400 ORDER BY 3 LIMIT 1;
  SELECT min(c.custodian_id) FILTER (WHERE a.username = 'trans_swiftcold'),
         min(c.custodian_id) FILTER (WHERE a.username = 'trans_frostline') INTO v_truck, v_truck2
  FROM app_users a JOIN custodians c ON c.org_id = a.org_id AND c.custodian_kind = 'vehicle'
  JOIN sensors x ON x.custodian_id = c.custodian_id AND x.class_code = 'FRIDGE' AND x.is_active;
  SELECT min(c.custodian_id) INTO v_hosp FROM custodians c JOIN sensors x USING (custodian_id)
  WHERE c.facility_type = 'hospital' AND x.class_code = 'FRIDGE' AND x.is_active;
  INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
  VALUES ('SIM-TEST-1', v_prod, 10, current_date, current_date + 300) RETURNING batch_id INTO b;
  INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
  VALUES ('SIM-TEST-2', v_prod, 10, current_date, current_date + 300) RETURNING batch_id INTO b2;
  PERFORM register_handoff(b, NULL, v_plant);
  PERFORM register_handoff(b2, NULL, v_plant);

  -- S1: at the plant only its manufacturer (and admins) may add readings
  FOREACH u IN ARRAY ARRAY['mfr_kestrel','trans_swiftcold','insp_ravi'] LOOP
    blocked := false;
    EXECUTE format('SET LOCAL ROLE %I', u);
    BEGIN PERFORM simulate_readings(b, 5, 1); EXCEPTION WHEN insufficient_privilege THEN blocked := true; END;
    RESET ROLE;
    ASSERT blocked, u || ' could add readings at the plant';
    RAISE NOTICE 'PASS S1 % cannot add readings for a batch at the Aurora plant', u;
  END LOOP;
  SET LOCAL ROLE mfr_aurora;
  PERFORM simulate_readings(b, 5, 1);
  ASSERT simulator_state(b)->>'verdict' = 'ok';
  RESET ROLE;
  RAISE NOTICE 'PASS S2 the manufacturer adds 5 C at its own plant: in range';

  -- S3: the pickup follows the simulated clock, and the right to add readings moves with the batch
  h := register_handoff(b, v_plant, v_truck, p_handoff_at => (SELECT max(handoff_at) + interval '1 minute' FROM custody_handoffs WHERE batch_id = b));
  SELECT handoff_at INTO t FROM custody_handoffs WHERE handoff_id = h;
  ASSERT t >= now() + interval '14 minutes', 'handoff did not follow the simulated clock';
  RAISE NOTICE 'PASS S3 the next handoff follows the simulated clock';
  FOREACH u IN ARRAY ARRAY['mfr_aurora','trans_frostline'] LOOP
    blocked := false;
    EXECUTE format('SET LOCAL ROLE %I', u);
    BEGIN PERFORM simulator_state(b); EXCEPTION WHEN insufficient_privilege THEN blocked := true; END;
    BEGIN PERFORM simulate_readings(b, 5, 1); blocked := false; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    RESET ROLE;
    ASSERT blocked, u || ' still has access after the pickup';
    RAISE NOTICE 'PASS S4 % has no access once the batch is in a SwiftCold truck', u;
  END LOOP;

  -- S5-S8: one odd reading, confirmed excursion, follow-on time, quarantine
  SELECT count(*) INTO led FROM ledger;
  before := (SELECT count(*) FROM sensor_readings r JOIN app_users a ON a.user_id = r.entered_by
          WHERE r.read_at >= now() AND a.username = 'trans_swiftcold');
  SET LOCAL ROLE trans_swiftcold;
  n := simulate_readings(b, 12, 1);
  ASSERT simulator_state(b)->>'verdict' = 'odd' AND (simulator_state(b)->>'minutes')::int = 0;
  RAISE NOTICE 'PASS S5 one reading of 12 C is only an odd reading';
  n := simulate_readings(b, 12, 1);
  s := simulator_state(b);
  ASSERT s->>'verdict' = 'excursion' AND (s->>'minutes')::int = 30, s::text;
  RAISE NOTICE 'PASS S6 a second one confirms the excursion (30 min)';
  n := simulate_readings(b, 12, 1);
  ASSERT (simulator_state(b)->>'minutes')::int = 45, simulator_state(b)::text;
  RAISE NOTICE 'PASS S7 more time in the same excursion is counted (45 min)';
  n := simulate_readings(b, 12, 24);
  RESET ROLE;
  ASSERT n >= 1 AND (SELECT status FROM batches WHERE batch_id = b) = 'quarantined', format('n=%s status=%s allowance=%s', n, (SELECT status FROM batches WHERE batch_id = b), v_allow);
  ASSERT (SELECT count(*) FROM ledger) = led + 3 + n, 'expected 3 excursions + the quarantines in the ledger';
  RAISE NOTICE 'PASS S8 above the allowance (% min) the batch is quarantined and sealed in the ledger', v_allow;
  blocked := false;
  BEGIN PERFORM register_handoff(b, v_truck, v_hosp); EXCEPTION WHEN check_violation THEN blocked := true; END;
  ASSERT blocked; RAISE NOTICE 'PASS S9 the quarantined batch cannot be handed to the hospital';
  blocked := false;
  SET LOCAL ROLE trans_swiftcold;
  BEGIN PERFORM simulate_readings(b, 5, 1); EXCEPTION WHEN check_violation THEN blocked := true; END;
  RESET ROLE;
  ASSERT blocked; RAISE NOTICE 'PASS S10 no readings can be added to a quarantined batch';

  -- S11: the next batch on that truck does not inherit the earlier problem
  PERFORM register_handoff(b2, v_plant, v_truck, p_handoff_at => (SELECT max(handoff_at) + interval '1 minute' FROM custody_handoffs WHERE batch_id = b2));
  ASSERT NOT EXISTS (SELECT 1 FROM v_excursion_batches WHERE batch_id = b2);
  RAISE NOTICE 'PASS S11 a batch loaded afterwards is not blamed for the earlier excursion';

  -- S11b: batches that already left the plant are not blamed for later readings there
  INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
  VALUES ('SIM-TEST-3', v_prod, 10, current_date, current_date + 300) RETURNING batch_id INTO b3;
  PERFORM register_handoff(b3, NULL, v_plant);
  SET LOCAL ROLE mfr_aurora;
  PERFORM simulate_readings(b3, -3, 2);
  ASSERT simulator_state(b3)->>'verdict' = 'excursion' AND (simulator_state(b3)->>'minutes')::int = 30;
  RESET ROLE;
  ASSERT NOT EXISTS (SELECT 1 FROM v_excursion_batches v JOIN excursions e USING (excursion_id)
                     WHERE v.batch_id IN (b, b2) AND e.max_temp_c = -3);
  RAISE NOTICE 'PASS S11b batches that already left are not blamed for later readings';

  -- S12: nobody can write readings directly or pretend to be someone else
  SET LOCAL ROLE trans_swiftcold;
  blocked := false;
  BEGIN INSERT INTO sensor_readings VALUES (1, now(), 5); EXCEPTION WHEN insufficient_privilege THEN blocked := true; END;
  ASSERT blocked;
  BEGIN PERFORM * FROM simulator_zone(b2); blocked := false; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
  ASSERT blocked; RAISE NOTICE 'PASS S12 direct inserts and the internal function are refused';
  ASSERT (SELECT count(*) FROM sensor_readings r JOIN app_users a ON a.user_id = r.entered_by
          WHERE r.read_at >= now() AND a.username = 'trans_swiftcold') = before + 27;
  RAISE NOTICE 'PASS S13 typed readings are stored with the name of the user';
  ASSERT (SELECT is_valid FROM verify_ledger()) AND NOT EXISTS (SELECT 1 FROM audit_source_vs_ledger());
  RAISE NOTICE 'PASS S14 the ledger is still valid';
END $$;
ROLLBACK;
