-- =====================================================================
-- 06_queries.sql  --  25 advanced analytical queries (run with psql)
--   docker compose exec db psql -U postgres -d coldchain -f /sql/06_queries.sql
-- Every query picks its own example batch/sensor dynamically, so the file
-- works on any generated dataset.
-- Techniques: window functions (LAG/LEAD, rolling AVG, RANK, NTILE,
-- FIRST_VALUE), CTEs, recursive CTEs, gaps-and-islands, ROLLUP, CUBE,
-- GROUPING SETS, FILTER, correlated/EXISTS subqueries, LATERAL joins,
-- range joins, DISTINCT ON, percentiles.
-- =====================================================================
SET search_path = coldchain, public;
\pset pager off
\timing on

\echo '=== Q1. Custody chain of one batch with dwell time per holder (LEAD window) ==='
WITH b AS (SELECT batch_id FROM custody_handoffs GROUP BY batch_id ORDER BY count(*) DESC, batch_id LIMIT 1)
SELECT h.batch_id,
       row_number() OVER w                                   AS step,
       coalesce(custodian_name(h.from_custodian_id), 'PRODUCTION') AS from_holder,
       custodian_name(h.to_custodian_id)                     AS to_holder,
       h.handoff_at,
       lead(h.handoff_at) OVER w - h.handoff_at              AS dwell_time
FROM custody_handoffs h JOIN b USING (batch_id)
WINDOW w AS (ORDER BY h.handoff_at, h.handoff_id)
ORDER BY step;

\echo '=== Q2. Longest dwell times at facilities (LAG) - where do batches sit the longest? ==='
WITH d AS (
  SELECT h.batch_id, h.from_custodian_id AS custodian_id,
         h.handoff_at - lag(h.handoff_at) OVER (PARTITION BY h.batch_id ORDER BY h.handoff_at, h.handoff_id) AS dwell
  FROM custody_handoffs h
)
SELECT f.facility_type, f.name, count(*) AS stays,
       justify_hours(avg(d.dwell)) AS avg_dwell, justify_hours(max(d.dwell)) AS max_dwell
FROM d JOIN custodians f ON f.custodian_id = d.custodian_id AND f.custodian_kind = 'facility'
WHERE d.dwell IS NOT NULL
GROUP BY f.facility_type, f.name
ORDER BY avg(d.dwell) DESC
LIMIT 10;

\echo '=== Q3. Rolling 1-hour and 24-hour moving averages for one vehicle sensor (ROWS / RANGE frames) ==='
WITH s AS (SELECT s.sensor_id FROM sensors s JOIN custodians c ON c.custodian_id = s.custodian_id
           WHERE c.custodian_kind = 'vehicle' ORDER BY s.sensor_id LIMIT 1)
SELECT r.sensor_id, r.read_at, r.temperature_c,
       round(avg(r.temperature_c) OVER (ORDER BY r.read_at ROWS BETWEEN 3 PRECEDING AND CURRENT ROW), 2) AS avg_1h,
       round(avg(r.temperature_c) OVER (ORDER BY r.read_at RANGE BETWEEN interval '24 hours' PRECEDING AND CURRENT ROW), 2) AS avg_24h,
       round(r.temperature_c - avg(r.temperature_c) OVER (ORDER BY r.read_at RANGE BETWEEN interval '24 hours' PRECEDING AND CURRENT ROW), 2) AS deviation
FROM sensor_readings r JOIN s USING (sensor_id)
WHERE r.read_at >= '2026-09-01' AND r.read_at < '2026-09-02'
ORDER BY r.read_at
LIMIT 20;

\echo '=== Q4. Excursion detection with gaps-and-islands (ROW_NUMBER difference method) ==='
WITH flagged AS (
  SELECT r.sensor_id, r.read_at, r.temperature_c,
         (r.temperature_c NOT BETWEEN tc.min_temp_c AND tc.max_temp_c) AS oor
  FROM sensor_readings r
  JOIN sensors s USING (sensor_id)
  JOIN temperature_classes tc USING (class_code)
  WHERE r.read_at >= '2026-08-01' AND r.read_at < '2026-09-01'
),
grp AS (
  SELECT *, row_number() OVER (PARTITION BY sensor_id ORDER BY read_at)
          - row_number() OVER (PARTITION BY sensor_id, oor ORDER BY read_at) AS island
  FROM flagged
)
SELECT sensor_id, min(read_at) AS started, max(read_at) + interval '15 min' AS ended,
       count(*) AS readings, min(temperature_c) AS min_t, max(temperature_c) AS max_t
FROM grp
WHERE oor
GROUP BY sensor_id, island
HAVING count(*) >= 2
ORDER BY count(*) DESC
LIMIT 10;

\echo '=== Q5. Sensor data gaps (offline > 1 hour) using LAG ==='
SELECT sensor_id, prev_read_at AS last_seen, read_at AS back_online, read_at - prev_read_at AS gap
FROM (
  SELECT sensor_id, read_at, lag(read_at) OVER (PARTITION BY sensor_id ORDER BY read_at) AS prev_read_at
  FROM sensor_readings
) x
WHERE read_at - prev_read_at > interval '1 hour'
ORDER BY gap DESC
LIMIT 10;

\echo '=== Q6. Batch genealogy: all descendants of the most-split root lot (recursive CTE) ==='
WITH RECURSIVE root AS (
  SELECT b.batch_id FROM batches b
  WHERE b.parent_batch_id IS NULL
  ORDER BY (SELECT count(*) FROM batches c WHERE c.parent_batch_id = b.batch_id) DESC,
           EXISTS (SELECT 1 FROM batches c JOIN batches g ON g.parent_batch_id = c.batch_id
                   WHERE c.parent_batch_id = b.batch_id) DESC, b.batch_id
  LIMIT 1
),
tree AS (
  SELECT b.batch_id, b.batch_code, b.parent_batch_id, b.quantity, b.status, 0 AS depth,
         b.batch_code::text AS path
  FROM batches b JOIN root USING (batch_id)
  UNION ALL
  SELECT c.batch_id, c.batch_code, c.parent_batch_id, c.quantity, c.status, t.depth + 1,
         t.path || ' > ' || c.batch_code
  FROM batches c JOIN tree t ON c.parent_batch_id = t.batch_id
)
SELECT repeat('   ', depth) || batch_code AS lot, depth, quantity, status, path
FROM tree ORDER BY path;

\echo '=== Q7. Ancestors of a grandchild lot up to its root (recursive CTE walking upward) ==='
WITH RECURSIVE up AS (
  SELECT b.batch_id, b.batch_code, b.parent_batch_id, 0 AS level
  FROM batches b
  WHERE b.batch_id = (SELECT g.batch_id FROM batches g JOIN batches p ON p.batch_id = g.parent_batch_id
                      WHERE p.parent_batch_id IS NOT NULL ORDER BY g.batch_id LIMIT 1)
  UNION ALL
  SELECT p.batch_id, p.batch_code, p.parent_batch_id, u.level + 1
  FROM batches p JOIN up u ON p.batch_id = u.parent_batch_id
)
SELECT level, batch_code, CASE WHEN parent_batch_id IS NULL THEN 'ROOT LOT' END AS note
FROM up ORDER BY level;

\echo '=== Q8. Shipment route as a path string (recursive CTE over chained legs) ==='
WITH RECURSIVE route AS (
  SELECT l.shipment_id, l.leg_no, l.to_facility_id,
         custodian_name(l.from_facility_id) || ' -> ' ||
         custodian_name(l.vehicle_id) || ' -> ' ||
         custodian_name(l.to_facility_id) AS path,
         l.arrived_at - l.departed_at AS travel
  FROM shipment_legs l WHERE l.leg_no = 1
  UNION ALL
  SELECT l.shipment_id, l.leg_no, l.to_facility_id,
         r.path || ' -> ' || custodian_name(l.vehicle_id) || ' -> ' ||
         custodian_name(l.to_facility_id),
         r.travel + (l.arrived_at - l.departed_at)
  FROM shipment_legs l
  JOIN route r ON r.shipment_id = l.shipment_id AND l.leg_no = r.leg_no + 1
              AND l.from_facility_id = r.to_facility_id
)
SELECT * FROM (
  SELECT DISTINCT ON (shipment_id) shipment_id, leg_no AS legs, travel AS total_in_vehicle, path
  FROM route
  ORDER BY shipment_id, leg_no DESC
) full_routes
ORDER BY legs DESC, shipment_id
LIMIT 8;

\echo '=== Q9. Recall impact: every facility that ever held any lot descended from a quarantined/exposed root ==='
WITH RECURSIVE bad_root AS (
  SELECT x.batch_id FROM mv_batch_exposure x
  JOIN batches b USING (batch_id)
  WHERE x.excursion_minutes > x.allowance_minutes AND b.parent_batch_id IS NULL
  ORDER BY x.excursion_minutes DESC LIMIT 1
),
family AS (
  SELECT batch_id FROM bad_root
  UNION ALL
  SELECT c.batch_id FROM batches c JOIN family f ON c.parent_batch_id = f.batch_id
)
SELECT f.facility_type, f.name, count(DISTINCT h.batch_id) AS lots_held,
       min(h.handoff_at) AS first_received
FROM family fam
JOIN custody_handoffs h ON h.batch_id = fam.batch_id
JOIN custodians f ON f.custodian_id = h.to_custodian_id AND f.custodian_kind = 'facility'
GROUP BY f.facility_type, f.name
ORDER BY first_received;

\echo '=== Q10. Exposure of each batch: readings outside the PRODUCT range during its custody (range join) ==='
WITH periods AS (
  SELECT cp.batch_id, cp.custodian_id, cp.held_from, cp.held_until FROM v_custody_periods cp
),
exp AS (
  SELECT p.batch_id,
         count(*) FILTER (WHERE r.temperature_c NOT BETWEEN pr.min_temp_c AND pr.max_temp_c) * 15 AS minutes_oor,
         count(*) AS readings
  FROM periods p
  JOIN batches b   ON b.batch_id = p.batch_id
  JOIN products pr ON pr.product_id = b.product_id
  JOIN sensors s   ON s.custodian_id = p.custodian_id AND s.class_code = pr.class_code
  JOIN sensor_readings r ON r.sensor_id = s.sensor_id AND r.read_at >= p.held_from AND r.read_at < p.held_until
  WHERE b.batch_id IN (SELECT batch_id FROM batches WHERE status IN ('active','in_transit','delivered'))
  GROUP BY p.batch_id
)
SELECT b.batch_code, b.status, e.readings, e.minutes_oor, pr.max_excursion_minutes AS allowance,
       CASE WHEN e.minutes_oor > pr.max_excursion_minutes THEN 'OVER' ELSE 'ok' END AS verdict
FROM exp e JOIN batches b USING (batch_id) JOIN products pr USING (product_id)
ORDER BY e.minutes_oor DESC
LIMIT 10;

\echo '=== Q11. ROLLUP: excursion minutes by manufacturer > product (with subtotals and grand total) ==='
SELECT coalesce(m.name, '== ALL MANUFACTURERS ==') AS manufacturer,
       coalesce(p.name, CASE WHEN m.name IS NOT NULL THEN '-- subtotal --' END) AS product,
       count(DISTINCT eb.batch_id) AS batches_exposed,
       sum(eb.exposure_minutes)    AS exposure_minutes
FROM v_excursion_batches eb
JOIN batches b       ON b.batch_id = eb.batch_id
JOIN products p      ON p.product_id = b.product_id
JOIN organizations m ON m.org_id = p.manufacturer_id
GROUP BY ROLLUP (m.name, p.name)
ORDER BY m.name NULLS LAST, p.name NULLS LAST;

\echo '=== Q12. CUBE: shipments by carrier x status (all combinations of subtotals) ==='
SELECT CASE WHEN grouping(c.name) = 1 THEN '(all carriers)' ELSE c.name END   AS carrier,
       CASE WHEN grouping(s.status) = 1 THEN '(all statuses)' ELSE s.status END AS status,
       count(*) AS shipments,
       grouping(c.name, s.status) AS grouping_level
FROM shipments s JOIN organizations c ON c.org_id = s.carrier_id
GROUP BY CUBE (c.name, s.status)
ORDER BY grouping_level, carrier, status;

\echo '=== Q13. GROUPING SETS: excursions by month, by temperature class, by custodian kind ==='
SELECT to_char(date_trunc('month', e.started_at), 'YYYY-MM') AS month,
       s.class_code, c.custodian_kind,
       count(*) AS excursions, sum(e.duration_minutes) AS minutes,
       count(*) FILTER (WHERE e.severity = 'critical') AS critical
FROM excursions e
JOIN sensors s    ON s.sensor_id = e.sensor_id
JOIN custodians c ON c.custodian_id = s.custodian_id
GROUP BY GROUPING SETS ((date_trunc('month', e.started_at)), (s.class_code), (c.custodian_kind), ())
ORDER BY month NULLS LAST, class_code NULLS LAST, custodian_kind NULLS LAST;

\echo '=== Q14. Correlated subquery: facilities whose average temperature runs warmer than their class average ==='
SELECT f.name, s.class_code, round(avg(r.temperature_c), 3) AS facility_avg,
       round((SELECT avg(r2.temperature_c) FROM sensor_readings r2 JOIN sensors s2 USING (sensor_id)
              WHERE s2.class_code = s.class_code AND r2.read_at >= '2026-10-01'), 3) AS class_avg
FROM sensor_readings r
JOIN sensors s    ON s.sensor_id = r.sensor_id
JOIN custodians f ON f.custodian_id = s.custodian_id AND f.custodian_kind = 'facility'
WHERE r.read_at >= '2026-10-01'
GROUP BY f.name, s.class_code
HAVING avg(r.temperature_c) > (SELECT avg(r2.temperature_c) FROM sensor_readings r2 JOIN sensors s2 USING (sensor_id)
                               WHERE s2.class_code = s.class_code AND r2.read_at >= '2026-10-01')
ORDER BY s.class_code, facility_avg DESC
LIMIT 10;

\echo '=== Q15. NOT EXISTS: "clean" delivered/consumed lots - never exposed, never a damaged-condition handoff ==='
SELECT p.name AS product, count(*) AS clean_lots, sum(b.quantity) AS units
FROM batches b JOIN products p USING (product_id)
WHERE b.status IN ('delivered','consumed')
  AND NOT EXISTS (SELECT 1 FROM v_excursion_batches eb WHERE eb.batch_id = b.batch_id)
  AND NOT EXISTS (SELECT 1 FROM custody_handoffs h WHERE h.batch_id = b.batch_id AND NOT h.condition_ok)
GROUP BY p.name
ORDER BY clean_lots DESC
LIMIT 10;

\echo '=== Q16. LATERAL: last 3 readings of every vehicle sensor ==='
SELECT v.registration_no, s.class_code, last3.read_at, last3.temperature_c
FROM custodians v
JOIN sensors s ON s.custodian_id = v.custodian_id AND v.custodian_kind = 'vehicle'
CROSS JOIN LATERAL (
  SELECT r.read_at, r.temperature_c FROM sensor_readings r
  WHERE r.sensor_id = s.sensor_id
  ORDER BY r.read_at DESC LIMIT 3
) last3
ORDER BY v.registration_no, last3.read_at DESC
LIMIT 15;

\echo '=== Q17. LATERAL: the 2 worst excursions on each carrier''s fleet ==='
SELECT c.name AS carrier, w.registration_no, w.started_at, w.duration_minutes, w.max_temp_c, w.severity
FROM organizations c
CROSS JOIN LATERAL (
  SELECT v.registration_no, e.started_at, e.duration_minutes, e.max_temp_c, e.severity
  FROM excursions e
  JOIN sensors s  ON s.sensor_id = e.sensor_id
  JOIN custodians v ON v.custodian_id = s.custodian_id AND v.custodian_kind = 'vehicle'
  WHERE v.org_id = c.org_id
  ORDER BY e.duration_minutes DESC
  LIMIT 2
) w
WHERE c.org_kind = 'carrier'
ORDER BY c.name, w.duration_minutes DESC;

\echo '=== Q18. Carrier ranking: excursions per 1000 transit hours (RANK, NTILE) ==='
SELECT carrier, legs_completed, transit_hours, vehicle_excursions, excursions_per_1000h,
       rank()  OVER (ORDER BY excursions_per_1000h)       AS rank_best_first,
       ntile(3) OVER (ORDER BY excursions_per_1000h)      AS tercile
FROM v_carrier_performance
ORDER BY rank_best_first;

\echo '=== Q19. Leg duration percentiles by vehicle type (ordered-set aggregates) ==='
SELECT v.vehicle_type,
       count(*) AS legs,
       percentile_cont(0.5)  WITHIN GROUP (ORDER BY l.arrived_at - l.departed_at) AS median,
       percentile_cont(0.9)  WITHIN GROUP (ORDER BY l.arrived_at - l.departed_at) AS p90,
       max(l.arrived_at - l.departed_at) AS worst
FROM shipment_legs l JOIN custodians v ON v.custodian_id = l.vehicle_id
WHERE l.arrived_at IS NOT NULL
GROUP BY v.vehicle_type;

\echo '=== Q20. Integrity check: handoffs whose sender is NOT the previous receiver (should return 0 rows) ==='
SELECT batch_id, handoff_id, from_custodian_id, prev_to
FROM (
  SELECT h.*, lag(h.to_custodian_id) OVER (PARTITION BY h.batch_id ORDER BY h.handoff_at, h.handoff_id) AS prev_to
  FROM custody_handoffs h
) x
WHERE prev_to IS NOT NULL AND from_custodian_id IS DISTINCT FROM prev_to;

\echo '=== Q21. Temperature at departure vs arrival of each leg (FIRST_VALUE / LAST_VALUE) ==='
SELECT DISTINCT l.leg_id, v.registration_no,
       first_value(r.temperature_c) OVER w AS temp_at_departure,
       last_value(r.temperature_c)  OVER w AS temp_at_arrival,
       max(r.temperature_c)         OVER w AS max_in_transit
FROM shipment_legs l
JOIN custodians v ON v.custodian_id = l.vehicle_id
JOIN sensors s  ON s.custodian_id = l.vehicle_id
JOIN sensor_readings r ON r.sensor_id = s.sensor_id AND r.read_at BETWEEN l.departed_at AND l.arrived_at
WHERE l.leg_id IN (SELECT leg_id FROM shipment_legs WHERE arrived_at IS NOT NULL ORDER BY leg_id LIMIT 8)
WINDOW w AS (PARTITION BY l.leg_id ORDER BY r.read_at ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
ORDER BY l.leg_id;

\echo '=== Q22. Running exposure total per batch and the moment it crossed its allowance (SUM OVER) ==='
WITH ex AS (
  SELECT eb.batch_id, e.started_at, eb.exposure_minutes, p.max_excursion_minutes AS allowance,
         sum(eb.exposure_minutes) OVER (PARTITION BY eb.batch_id ORDER BY e.started_at) AS running_total
  FROM v_excursion_batches eb
  JOIN excursions e USING (excursion_id)
  JOIN batches b ON b.batch_id = eb.batch_id
  JOIN products p ON p.product_id = b.product_id
)
SELECT DISTINCT ON (batch_id) b.batch_code, ex.started_at AS crossed_at, ex.running_total, ex.allowance
FROM ex JOIN batches b USING (batch_id)
WHERE ex.running_total > ex.allowance
ORDER BY batch_id, ex.started_at
LIMIT 10;

\echo '=== Q23. Pivot with FILTER: monthly excursion counts per temperature class ==='
SELECT to_char(date_trunc('month', e.started_at), 'YYYY-MM') AS month,
       count(*) FILTER (WHERE s.class_code = 'FRIDGE')  AS fridge,
       count(*) FILTER (WHERE s.class_code = 'FREEZER') AS freezer,
       count(*) FILTER (WHERE s.class_code = 'ULTRA')   AS ultra,
       count(*) AS total
FROM excursions e JOIN sensors s USING (sensor_id)
GROUP BY 1 ORDER BY 1;

\echo '=== Q24. Ledger self-check with LAG: every block must point at its predecessor (expect 0 rows) ==='
SELECT block_no, prev_hash, prev_row_hash
FROM (SELECT block_no, prev_hash, lag(row_hash) OVER (ORDER BY block_no) AS prev_row_hash FROM ledger) x
WHERE block_no > 1 AND prev_hash IS DISTINCT FROM prev_row_hash;

\echo '=== Q25. Lots still in circulation that expire within 60 days of the data end, with their location ==='
SELECT bc.batch_code, bc.product, bc.status, bc.current_holder, bc.expires_on,
       bc.expires_on - DATE '2026-11-01' AS days_left_at_data_end
FROM v_batch_current_status bc
WHERE bc.status IN ('active','in_transit','delivered')
  AND bc.expires_on < DATE '2026-11-01' + 60
ORDER BY bc.expires_on;

\echo '=== Bonus: dashboards ==='
SELECT * FROM v_at_risk_batches LIMIT 10;
SELECT facility, month, pct_in_range, excursions, compliance_status
FROM mv_facility_compliance WHERE compliance_status <> 'COMPLIANT' ORDER BY month DESC, pct_in_range LIMIT 10;
