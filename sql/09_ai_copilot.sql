-- =====================================================================
-- 09_ai_copilot.sql  --  "Ask AI": the AI writes SQL, the DATABASE decides
-- what it may do.  The AI's SQL is treated as untrusted input:
--   1. it runs as the logged-in user           -> GRANTs + row-level security
--   2. through ai_run_select(), which is STABLE -> one read-only query, no
--      INSERT/UPDATE/DELETE, no SET ROLE / RESET ROLE, no second statement
--   3. set_config() is revoked from everyone but the web login, so a SELECT
--      cannot switch role either (the web login may act as every demo user)
--   4. it refuses to run outside a READ ONLY transaction, so calling one of our
--      writing functions (e.g. split_batch) from a SELECT fails as well
--   5. the app adds a time limit and a row limit
-- Re-runnable; changes no data.
-- =====================================================================
SET search_path = coldchain, public;

-- SELECT set_config('role', 'admin_asha', false) would otherwise be an
-- ordinary function call that turns a manufacturer into an admin.
REVOKE EXECUTE ON FUNCTION pg_catalog.set_config(text, text, boolean) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION pg_catalog.set_config(text, text, boolean) TO cc_webapp;

CREATE OR REPLACE FUNCTION ai_run_select(p_sql text, p_max_rows int DEFAULT 200)
RETURNS SETOF json LANGUAGE plpgsql STABLE SECURITY INVOKER AS $$
DECLARE
  r record;
BEGIN
  IF current_setting('transaction_read_only') <> 'on' THEN
    RAISE EXCEPTION 'AI queries only run in a READ ONLY transaction' USING ERRCODE = 'insufficient_privilege';
  END IF;
  -- the cursor loop accepts exactly one statement that returns rows
  FOR r IN EXECUTE format(E'SELECT row_to_json(ai_q) AS j FROM (\n%s\n) AS ai_q LIMIT %s',
                          p_sql, least(greatest(p_max_rows, 1), 1000))
  LOOP
    RETURN NEXT r.j;
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION ai_run_select(text, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ai_run_select(text, int)
      TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;

-- ---------------------------------------------------------------------
-- Temperature risk of the caller's OWN batches, with the reason.
-- Manufacturers and transporters cannot read sensor data or excursions, so
-- this view runs with its owner's rights and filters by the caller itself
-- (same rules as the row-level security policies in 05_security.sql).
-- It repeats the overlap rule of v_excursion_batches because that view is
-- security_invoker, so it would check the caller's rights on excursions.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_my_batch_risk WITH (security_barrier = true) AS
SELECT b.batch_id, b.batch_code, p.name AS product, b.status, b.quantity, b.expires_on,
       x.excursion_minutes, x.allowance_minutes, x.exposure_ratio, x.n_excursions, x.n_critical_excursions,
       CASE WHEN x.exposure_ratio > 1 OR x.n_critical_excursions > 0 THEN 'SPOILAGE LIKELY'
            WHEN x.exposure_ratio >= 0.75 THEN 'HIGH'
            WHEN x.exposure_ratio >= 0.5  THEN 'ELEVATED'
            ELSE 'LOW' END AS risk_level,
       custodian_name(current_custodian(b.batch_id)) AS current_holder,
       b.quarantine_reason,
       (SELECT string_agg(format('%s: %s excursion, %s min, %s to %s C on %s', custodian_name(s.custodian_id),
                                 e.severity,
                                 greatest(1, ceil(extract(epoch FROM least(e.ended_at, cp.held_until)
                                                                    - greatest(e.started_at, cp.held_from)) / 60))::int,
                                 e.min_temp_c, e.max_temp_c,
                                 to_char(e.started_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY')),
                          '; ' ORDER BY e.started_at)
        FROM (SELECT h.to_custodian_id AS custodian_id, h.handoff_at AS held_from,
                     coalesce(lead(h.handoff_at) OVER (ORDER BY h.handoff_at, h.handoff_id),
                              b.closed_at, 'infinity'::timestamptz) AS held_until
              FROM custody_handoffs h WHERE h.batch_id = b.batch_id) cp
        JOIN sensors s    ON s.custodian_id = cp.custodian_id AND s.class_code = p.class_code
        JOIN excursions e ON e.sensor_id = s.sensor_id
                         AND cp.held_from < e.ended_at AND cp.held_until > e.started_at) AS excursion_details
FROM batches b
JOIN products p           ON p.product_id = b.product_id
JOIN mv_batch_exposure x  ON x.batch_id = b.batch_id
WHERE pg_has_role(current_user, 'cc_inspector', 'MEMBER')
   OR pg_has_role(current_user, 'cc_admin', 'MEMBER')
   OR p.manufacturer_id = app_manufacturer_id()
   OR EXISTS (SELECT 1 FROM shipment_batches sb JOIN shipments sh ON sh.shipment_id = sb.shipment_id
              WHERE sb.batch_id = b.batch_id AND sh.carrier_id = app_carrier_id());
REVOKE ALL ON v_my_batch_risk FROM PUBLIC;
GRANT SELECT ON v_my_batch_risk TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
