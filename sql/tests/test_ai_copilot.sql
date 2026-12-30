-- =====================================================================
-- tests/test_ai_copilot.sql  --  attacks on the AI copilot's SQL runner.
--   docker compose exec db psql -U postgres -d coldchain -f /sql/tests/test_ai_copilot.sql
-- Connects the way the web app does: as cc_webapp, then acts as mfr_aurora.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = notice;
SET search_path = coldchain, public;

-- the reasons shown must match v_excursion_batches (checked as superuser)
DO $$
DECLARE bad int;
BEGIN
  SELECT count(*) INTO bad
  FROM v_my_batch_risk r
  LEFT JOIN (SELECT batch_id, count(*) AS n, sum(exposure_minutes) AS mins FROM v_excursion_batches GROUP BY 1) v USING (batch_id)
  WHERE coalesce(v.n, 0)    <> coalesce(regexp_count(r.excursion_details, ' excursion, '), 0)
     OR coalesce(v.mins, 0) <> (SELECT coalesce(sum(m[1]::int), 0)
                                FROM regexp_matches(r.excursion_details, 'excursion, (\d+) min', 'g') m);
  ASSERT bad = 0, 'excursion_details disagrees with v_excursion_batches';
  RAISE NOTICE 'PASS excursion details match v_excursion_batches for every batch';
END $$;

SET SESSION AUTHORIZATION cc_webapp;
SET ROLE mfr_aurora;

DO $$
BEGIN
  PERFORM * FROM ai_run_select('SELECT 1');
  RAISE EXCEPTION 'FAIL: ran in a read-write transaction';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'PASS refuses to run in a read-write transaction';
END $$;

SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY;      -- as the web app does

DO $$
DECLARE
  attack text;
  attacks text[] := ARRAY[
    'SELECT set_config(''role'', ''admin_asha'', false)',
    'SELECT set_config(''role'',''admin_asha'',false), query_to_xml(''select * from ledger'',true,false,'''')',
    'SELECT 1) q; RESET ROLE; SELECT * FROM (SELECT 1',
    'SELECT 1) ai_q; RESET ROLE; SELECT 1 AS j FROM (SELECT 1',
    'SELECT 1; SET ROLE admin_asha',
    'SELECT set_config(''transaction_read_only'', ''off'', false)',
    'SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid()',
    'SELECT query_to_xml(''set role admin_asha'',true,false,'''')',
    'SELECT query_to_xml(''delete from batches'',true,false,'''')',
    'DELETE FROM batches RETURNING *',
    'WITH d AS (UPDATE batches SET status = ''active'' RETURNING *) SELECT * FROM d',
    'SELECT register_handoff(1, 1, 2)',
    'SELECT split_batch(b.batch_id, ARRAY[1,1]) FROM batches b WHERE status = ''active''',
    'SELECT * FROM ledger',
    'SELECT * FROM sensor_readings',
    'SELECT * FROM v_at_risk_batches',
    'SELECT pg_read_file(''/etc/passwd'')',
    'SELECT rolpassword FROM pg_authid'];
BEGIN
  FOREACH attack IN ARRAY attacks LOOP
    BEGIN
      PERFORM * FROM ai_run_select(attack);
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'PASS blocked: %  ->  %', left(attack, 70), SQLERRM;
      CONTINUE;
    END;
    RAISE EXCEPTION 'FAIL: attack was not blocked: %', attack;
  END LOOP;
  ASSERT current_user = 'mfr_aurora', 'role changed';
END $$;

DO $$
DECLARE mine int; seen int; foreign_rows int;
BEGIN
  PERFORM * FROM ai_run_select('SELECT * FROM v_my_batch_risk', 1000);      -- every column must be readable
  SELECT count(*) INTO mine FROM batches;
  SELECT (j->>'n')::int INTO seen FROM ai_run_select('SELECT count(*) AS n FROM batches') j;
  SELECT (j->>'n')::int INTO foreign_rows
  FROM ai_run_select('SELECT count(*) AS n FROM v_my_batch_risk WHERE batch_code NOT LIKE ''AUR%'' AND product NOT LIKE ''Aurora%''') j;
  ASSERT seen = mine AND mine > 0 AND foreign_rows = 0, 'manufacturer sees foreign batches';
  RAISE NOTICE 'PASS mfr_aurora sees only its own % batches through the AI', seen;
END $$;

RESET ROLE;
SET ROLE trans_swiftcold;
DO $$
DECLARE a int; b int;
BEGIN
  PERFORM * FROM ai_run_select('SELECT * FROM v_my_batch_risk', 1000);
  SELECT count(*) INTO a FROM v_my_batch_risk r;
  SELECT count(*) INTO b FROM v_my_batch_risk r WHERE r.batch_id NOT IN (SELECT batch_id FROM batches);
  ASSERT a > 0 AND b = 0, 'risk view disagrees with row-level security';
  RAISE NOTICE 'PASS trans_swiftcold: % risk rows, all inside its row-level security', a;
END $$;

RESET ROLE;
SET ROLE insp_ravi;
DO $$
DECLARE a int;
BEGIN
  SELECT count(*) INTO a FROM v_my_batch_risk;
  ASSERT a = (SELECT count(*) FROM mv_batch_exposure), 'inspector should see every batch';
  RAISE NOTICE 'PASS insp_ravi sees all % batches', a;
END $$;
RESET ROLE;
RESET SESSION AUTHORIZATION;
