-- =====================================================================
-- 10_live_map.sql  --  temperatures per trip for the "Live map" page.
-- A trip is one shipment leg. Manufacturers and transporters cannot read
-- sensor_readings, so this view runs with its owner's rights and filters by
-- the caller itself (same rules as the shipments policies in 05_security.sql).
-- Re-runnable; changes no data.
-- =====================================================================
SET search_path = coldchain, public;

CREATE OR REPLACE VIEW v_my_trip_temps WITH (security_barrier = true) AS
SELECT l.leg_id, s.class_code, tc.min_temp_c, tc.max_temp_c,
       r.minutes, r.temps,          -- parallel arrays: minutes after departure, temperature
       x.excursions                 -- confirmed excursions: [{from, to, severity}], minutes after departure
FROM shipment_legs l
JOIN shipments sh ON sh.shipment_id = l.shipment_id
JOIN sensors s    ON s.custodian_id = l.vehicle_id
JOIN temperature_classes tc ON tc.class_code = s.class_code
CROSS JOIN LATERAL (SELECT coalesce(l.arrived_at, greatest(sh.planned_arrival, l.departed_at)) AS until_at) e
CROSS JOIN LATERAL (
  SELECT array_agg((extract(epoch FROM sr.read_at - l.departed_at) / 60)::int ORDER BY sr.read_at) AS minutes,
         array_agg(sr.temperature_c ORDER BY sr.read_at) AS temps
  FROM sensor_readings sr
  WHERE sr.sensor_id = s.sensor_id AND sr.read_at >= l.departed_at AND sr.read_at <= e.until_at) r
CROSS JOIN LATERAL (
  SELECT coalesce(json_agg(json_build_object(
           'from', (extract(epoch FROM ex.started_at - l.departed_at) / 60)::int,
           'to',   (extract(epoch FROM ex.ended_at   - l.departed_at) / 60)::int,
           'severity', ex.severity) ORDER BY ex.started_at), '[]'::json) AS excursions
  FROM excursions ex
  WHERE ex.sensor_id = s.sensor_id AND ex.started_at < e.until_at AND ex.ended_at > l.departed_at) x
WHERE l.departed_at IS NOT NULL
  AND (pg_has_role(current_user, 'cc_inspector', 'MEMBER')
    OR pg_has_role(current_user, 'cc_admin', 'MEMBER')
    OR sh.carrier_id = app_carrier_id()
    OR EXISTS (SELECT 1 FROM custodians o WHERE o.custodian_id = sh.origin_facility_id
                 AND o.custodian_kind = 'facility' AND o.org_id = app_manufacturer_id())
    OR EXISTS (SELECT 1 FROM shipment_batches sb JOIN batches b ON b.batch_id = sb.batch_id
               JOIN products p ON p.product_id = b.product_id
               WHERE sb.shipment_id = sh.shipment_id AND p.manufacturer_id = app_manufacturer_id()));
REVOKE ALL ON v_my_trip_temps FROM PUBLIC;
GRANT SELECT ON v_my_trip_temps TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
