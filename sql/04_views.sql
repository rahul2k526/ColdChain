-- =====================================================================
-- 04_views.sql  --  Views and materialized views for dashboards
-- All plain views are security_invoker so row-level security of the
-- underlying tables applies to the person querying the view.
-- Materialized views do NOT support RLS -> only inspector/admin may read them.
-- =====================================================================
SET search_path = coldchain, public;

-- ---------------------------------------------------------------------
-- V1. Custody periods: one row per (batch, holder, from, until)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_custody_periods WITH (security_invoker = true) AS
SELECT h.handoff_id,
       h.batch_id,
       h.to_custodian_id                         AS custodian_id,
       c.custodian_kind,
       h.leg_id,
       h.handoff_at                              AS held_from,
       coalesce(lead(h.handoff_at) OVER w, b.closed_at, 'infinity'::timestamptz) AS held_until,
       row_number() OVER w                       AS custody_seq
FROM custody_handoffs h
JOIN batches    b ON b.batch_id = h.batch_id
JOIN custodians c ON c.custodian_id = h.to_custodian_id
WINDOW w AS (PARTITION BY h.batch_id ORDER BY h.handoff_at, h.handoff_id);

-- ---------------------------------------------------------------------
-- V2. Where is every batch right now?
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_batch_current_status WITH (security_invoker = true) AS
SELECT b.batch_id, b.batch_code, p.name AS product, m.name AS manufacturer,
       p.class_code, b.quantity, b.status,
       cur.to_custodian_id                    AS custodian_id,
       custodian_name(cur.to_custodian_id)    AS current_holder,
       c.custodian_kind                       AS holder_kind,
       cur.handoff_at                         AS held_since,
       b.expires_on,
       (b.expires_on - current_date)          AS days_to_expiry
FROM batches b
JOIN products p      ON p.product_id = b.product_id
JOIN organizations m ON m.org_id = p.manufacturer_id
LEFT JOIN LATERAL (
  SELECT h.to_custodian_id, h.handoff_at
  FROM custody_handoffs h
  WHERE h.batch_id = b.batch_id
  ORDER BY h.handoff_at DESC, h.handoff_id DESC
  LIMIT 1) cur ON true
LEFT JOIN custodians c ON c.custodian_id = cur.to_custodian_id;

-- ---------------------------------------------------------------------
-- V3. Shipment overview with planned vs actual timing
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_shipment_overview WITH (security_invoker = true) AS
SELECT s.shipment_id, s.shipment_code, ca.name AS carrier, s.status,
       fo.name AS origin, fd.name AS destination,
       (SELECT count(*) FROM shipment_batches sb WHERE sb.shipment_id = s.shipment_id) AS n_batches,
       lg.n_legs, s.planned_departure, lg.first_departure,
       s.planned_arrival, lg.last_arrival,
       round(extract(epoch FROM lg.last_arrival - s.planned_arrival) / 3600.0, 1) AS arrival_delay_h
FROM shipments s
JOIN organizations ca ON ca.org_id = s.carrier_id
JOIN custodians fo ON fo.custodian_id = s.origin_facility_id
JOIN custodians fd ON fd.custodian_id = s.destination_facility_id
LEFT JOIN LATERAL (
  SELECT count(*) AS n_legs, min(l.departed_at) AS first_departure,
         CASE WHEN bool_and(l.arrived_at IS NOT NULL) THEN max(l.arrived_at) END AS last_arrival
  FROM shipment_legs l WHERE l.shipment_id = s.shipment_id) lg ON true;

-- ---------------------------------------------------------------------
-- V4. Which batches did each excursion affect?  (replaces a link table)
--     Batch held by the sensor's custodian, in the sensor's temperature
--     class, while the excursion was happening (interval overlap).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_excursion_batches WITH (security_invoker = true) AS
SELECT e.excursion_id, cp.batch_id,
       greatest(1, ceil(extract(epoch FROM least(e.ended_at, cp.held_until)
                                          - greatest(e.started_at, cp.held_from)) / 60))::int AS exposure_minutes
FROM excursions e
JOIN sensors s           ON s.sensor_id = e.sensor_id
JOIN v_custody_periods cp ON cp.custodian_id = s.custodian_id
                         AND cp.held_from < e.ended_at AND cp.held_until > e.started_at
JOIN batches b           ON b.batch_id = cp.batch_id
JOIN products pr         ON pr.product_id = b.product_id AND pr.class_code = s.class_code;

-- ---------------------------------------------------------------------
-- MV1. Per-batch temperature exposure (expensive range join -> materialized)
--   minutes_out_of_range_raw : every out-of-range reading counted (incl. single glitches)
--   excursion_minutes        : only confirmed excursions (>= 2 consecutive readings)
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mv_batch_exposure CASCADE;
CREATE MATERIALIZED VIEW mv_batch_exposure AS
WITH periods AS (
  SELECT h.batch_id, h.to_custodian_id AS custodian_id, h.handoff_at AS held_from,
         coalesce(lead(h.handoff_at) OVER (PARTITION BY h.batch_id ORDER BY h.handoff_at, h.handoff_id),
                  b.closed_at, 'infinity'::timestamptz) AS held_until
  FROM custody_handoffs h JOIN batches b USING (batch_id)
),
rd AS (
  SELECT p.batch_id, sr.temperature_c, s.reading_interval_min AS ival,
         (sr.temperature_c < pr.min_temp_c OR sr.temperature_c > pr.max_temp_c) AS oor
  FROM periods p
  JOIN batches  b  ON b.batch_id = p.batch_id
  JOIN products pr ON pr.product_id = b.product_id
  JOIN sensors  s  ON s.custodian_id = p.custodian_id AND s.class_code = pr.class_code
  JOIN sensor_readings sr ON sr.sensor_id = s.sensor_id
                         AND sr.read_at >= p.held_from AND sr.read_at < p.held_until
),
agg AS (
  SELECT batch_id,
         count(*)                                AS readings,
         sum(ival)                               AS minutes_monitored,
         coalesce(sum(ival) FILTER (WHERE oor), 0) AS minutes_out_of_range_raw,
         min(temperature_c)                      AS min_temp_c,
         max(temperature_c)                      AS max_temp_c,
         round(avg(temperature_c), 3)            AS avg_temp_c,
         round(stddev_samp(temperature_c), 3)    AS std_temp_c
  FROM rd GROUP BY batch_id
),
exc AS (
  SELECT eb.batch_id, count(*) AS n_excursions, sum(eb.exposure_minutes) AS excursion_minutes,
         count(*) FILTER (WHERE e.severity = 'critical') AS n_critical
  FROM v_excursion_batches eb JOIN excursions e USING (excursion_id)
  GROUP BY eb.batch_id
)
SELECT b.batch_id, b.batch_code, b.product_id, pr.class_code, b.status,
       coalesce(a.readings, 0)                 AS readings,
       coalesce(a.minutes_monitored, 0)        AS minutes_monitored,
       coalesce(a.minutes_out_of_range_raw, 0) AS minutes_out_of_range_raw,
       coalesce(x.n_excursions, 0)             AS n_excursions,
       coalesce(x.n_critical, 0)               AS n_critical_excursions,
       coalesce(x.excursion_minutes, 0)        AS excursion_minutes,
       pr.max_excursion_minutes                AS allowance_minutes,
       round(coalesce(x.excursion_minutes, 0)::numeric / pr.max_excursion_minutes, 3) AS exposure_ratio,
       a.min_temp_c, a.max_temp_c, a.avg_temp_c, a.std_temp_c
FROM batches b
JOIN products pr ON pr.product_id = b.product_id
LEFT JOIN agg a  ON a.batch_id = b.batch_id
LEFT JOIN exc x  ON x.batch_id = b.batch_id
WITH NO DATA;

CREATE UNIQUE INDEX ux_mv_batch_exposure ON mv_batch_exposure (batch_id);   -- enables REFRESH ... CONCURRENTLY

-- ---------------------------------------------------------------------
-- V5. At-risk batches: still in circulation and >= 50 % of allowance used
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_at_risk_batches AS
SELECT x.batch_id, x.batch_code, p.name AS product, x.class_code, x.status,
       x.excursion_minutes, x.allowance_minutes, x.exposure_ratio,
       x.n_excursions, x.n_critical_excursions,
       CASE WHEN x.exposure_ratio > 1 OR x.n_critical_excursions > 0 THEN 'SPOILAGE LIKELY'
            WHEN x.exposure_ratio >= 0.75 THEN 'HIGH'
            ELSE 'ELEVATED' END AS risk_level,
       custodian_name(current_custodian(x.batch_id)) AS current_holder
FROM mv_batch_exposure x
JOIN products p ON p.product_id = x.product_id
WHERE x.status IN ('active','in_transit','delivered','quarantined')
  AND (x.exposure_ratio >= 0.5 OR x.n_critical_excursions > 0)
ORDER BY x.exposure_ratio DESC;

-- ---------------------------------------------------------------------
-- MV2. Facility compliance per month (% of readings in range, excursions)
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mv_facility_compliance CASCADE;
CREATE MATERIALIZED VIEW mv_facility_compliance AS
WITH rd AS (
  SELECT f.custodian_id AS facility_id, date_trunc('month', r.read_at)::date AS month,
         count(*) AS readings,
         count(*) FILTER (WHERE r.temperature_c BETWEEN tc.min_temp_c AND tc.max_temp_c) AS in_range
  FROM sensor_readings r
  JOIN sensors s ON s.sensor_id = r.sensor_id
  JOIN temperature_classes tc ON tc.class_code = s.class_code
  JOIN custodians f ON f.custodian_id = s.custodian_id AND f.custodian_kind = 'facility'
  GROUP BY f.custodian_id, date_trunc('month', r.read_at)
),
ex AS (
  SELECT s.custodian_id AS facility_id, date_trunc('month', e.started_at)::date AS month,
         count(*) AS excursions,
         count(*) FILTER (WHERE e.severity = 'critical') AS critical,
         sum(e.duration_minutes) AS excursion_minutes
  FROM excursions e JOIN sensors s ON s.sensor_id = e.sensor_id
  GROUP BY s.custodian_id, date_trunc('month', e.started_at)
)
SELECT f.custodian_id AS facility_id, f.name AS facility, f.facility_type, f.state, rd.month,
       rd.readings, rd.in_range,
       round(100.0 * rd.in_range / rd.readings, 2)  AS pct_in_range,
       coalesce(ex.excursions, 0)                   AS excursions,
       coalesce(ex.critical, 0)                     AS critical_excursions,
       coalesce(ex.excursion_minutes, 0)            AS excursion_minutes,
       CASE WHEN coalesce(ex.critical, 0) > 0 OR 100.0 * rd.in_range / rd.readings < 98 THEN 'NON-COMPLIANT'
            WHEN coalesce(ex.excursions, 0) > 0 THEN 'WATCH'
            ELSE 'COMPLIANT' END                    AS compliance_status
FROM rd
JOIN custodians f ON f.custodian_id = rd.facility_id
LEFT JOIN ex ON ex.facility_id = rd.facility_id AND ex.month = rd.month
WITH NO DATA;

CREATE UNIQUE INDEX ux_mv_facility_compliance ON mv_facility_compliance (facility_id, month);

-- ---------------------------------------------------------------------
-- V6. Carrier performance (excursions per 1000 vehicle-hours in custody)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_carrier_performance WITH (security_invoker = true) AS
WITH legs AS (
  SELECT v.org_id AS carrier_id, count(*) AS legs,
         sum(extract(epoch FROM l.arrived_at - l.departed_at) / 3600.0) AS transit_hours
  FROM shipment_legs l JOIN custodians v ON v.custodian_id = l.vehicle_id
  WHERE l.arrived_at IS NOT NULL
  GROUP BY v.org_id
),
ex AS (
  SELECT v.org_id AS carrier_id, count(*) AS excursions,
         count(*) FILTER (WHERE e.severity = 'critical') AS critical
  FROM excursions e
  JOIN sensors s    ON s.sensor_id = e.sensor_id
  JOIN custodians v ON v.custodian_id = s.custodian_id AND v.custodian_kind = 'vehicle'
  GROUP BY v.org_id
)
SELECT c.org_id AS carrier_id, c.name AS carrier, coalesce(l.legs, 0) AS legs_completed,
       round(coalesce(l.transit_hours, 0)::numeric, 1) AS transit_hours,
       coalesce(ex.excursions, 0) AS vehicle_excursions,
       coalesce(ex.critical, 0)   AS critical_excursions,
       round(1000.0 * coalesce(ex.excursions, 0) / nullif(l.transit_hours, 0)::numeric, 2) AS excursions_per_1000h
FROM organizations c
LEFT JOIN legs l ON l.carrier_id = c.org_id
LEFT JOIN ex     ON ex.carrier_id = c.org_id
WHERE c.org_kind = 'carrier';

-- ---------------------------------------------------------------------
-- V7. Human-readable ledger feed
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_ledger_feed AS
SELECT l.block_no, l.event_type, l.entity_id, l.created_at, l.created_by,
       left(l.row_hash, 16) || '…' AS hash_prefix,
       CASE l.event_type
         WHEN 'CUSTODY_HANDOFF' THEN format('batch %s: %s -> %s',
              l.payload->>'batch_id',
              coalesce(custodian_name((l.payload->>'from_custodian_id')::int), 'PRODUCTION'),
              custodian_name((l.payload->>'to_custodian_id')::int))
         WHEN 'EXCURSION' THEN format('sensor %s: %s excursion, %s min, %s..%s C',
              l.payload->>'sensor_id', l.payload->>'severity', l.payload->>'duration_minutes',
              l.payload->>'min_temp_c', l.payload->>'max_temp_c')
         WHEN 'QUARANTINE' THEN format('batch %s quarantined: %s', l.payload->>'batch_code', l.payload->>'quarantine_reason')
         WHEN 'QUARANTINE_RELEASE' THEN format('batch %s released from quarantine', l.payload->>'batch_code')
         WHEN 'ANCHOR' THEN format('Merkle root of blocks 1..%s anchored (tx %s)',
              l.payload->>'up_to_block', coalesce(left(l.payload->>'tx_hash', 18), 'none'))
         ELSE l.payload::text END AS summary
FROM ledger l;
