-- tests/test_live_map.sql -- the map view must show exactly the trips row-level security allows.
--   docker compose exec db psql -U postgres -d coldchain -f /sql/tests/test_live_map.sql
\set ON_ERROR_STOP on
SET client_min_messages = notice;
SET search_path = coldchain, public;
DO $$
DECLARE u text; mine int; seen int; extra int; total int := (SELECT count(*) FROM shipment_legs WHERE departed_at IS NOT NULL);
BEGIN
  FOREACH u IN ARRAY ARRAY['mfr_aurora','mfr_kestrel','trans_swiftcold','trans_frostline','insp_ravi','admin_asha'] LOOP
    EXECUTE format('SET LOCAL ROLE %I', u);
    SELECT count(*) INTO mine FROM shipment_legs WHERE departed_at IS NOT NULL;       -- filtered by RLS
    SELECT count(*), count(*) FILTER (WHERE leg_id NOT IN (SELECT leg_id FROM shipment_legs))
      INTO seen, extra FROM v_my_trip_temps;
    ASSERT seen = mine AND extra = 0 AND seen > 0, format('%s: %s trips by RLS, %s in the view, %s foreign', u, mine, seen, extra);
    ASSERT u IN ('insp_ravi','admin_asha') = (seen = total), u || ': wrong scope';
    RAISE NOTICE 'PASS % sees the temperatures of exactly its own % of % trips', u, seen, total;
    RESET ROLE;
  END LOOP;
END $$;
