-- =====================================================================
-- 08_ml.sql  --  AI add-on: feature engineering IN SQL + result tables
--   * ml_sensor_hour_features : per sensor-hour stats (Isolation Forest input)
--   * ml_batch_features       : per batch exposure/journey stats (classifier input)
--   * v_rule_spoilage_label   : the rule-based label the classifier learns
--   * ml_predictions          : batch risk scores and sensor-hour anomaly scores written back
-- =====================================================================
SET search_path = coldchain, public;

-- re-runnable
DROP VIEW  IF EXISTS v_batch_risk, v_ml_only_anomalies, ml_batch_features, v_rule_spoilage_label,
                     ml_sensor_hour_features CASCADE;
DROP TABLE IF EXISTS ml_predictions CASCADE;

-- ---------------------------------------------------------------------
-- Sensor-hour features. Temperatures are normalised by the class band so
-- FRIDGE / FREEZER / ULTRA sensors are comparable:
--   norm = (t - band_mid) / band_half_width   -> in-range readings are in [-1, 1]
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ml_sensor_hour_features AS
WITH rd AS (
  SELECT r.sensor_id, r.read_at, r.temperature_c, s.reading_interval_min AS ival,
         tc.min_temp_c AS lo, tc.max_temp_c AS hi,
         (tc.min_temp_c + tc.max_temp_c) / 2 AS mid,
         (tc.max_temp_c - tc.min_temp_c) / 2 AS half,
         r.temperature_c - lag(r.temperature_c) OVER (PARTITION BY r.sensor_id ORDER BY r.read_at) AS delta
  FROM sensor_readings r
  JOIN sensors s USING (sensor_id)
  JOIN temperature_classes tc USING (class_code)
),
hourly AS (
  SELECT sensor_id, date_trunc('hour', read_at) AS hour_start,
         count(*)                                             AS n_readings,
         avg((temperature_c - mid) / half)                    AS norm_mean,
         coalesce(stddev_pop(temperature_c / half), 0)        AS norm_std,
         max((temperature_c - mid) / half)                    AS norm_max,
         min((temperature_c - mid) / half)                    AS norm_min,
         coalesce(max(abs(delta) / half), 0)                  AS norm_max_jump,
         coalesce(sum(ival) FILTER (WHERE temperature_c < lo OR temperature_c > hi), 0) AS minutes_out_of_range
  FROM rd
  GROUP BY sensor_id, date_trunc('hour', read_at)
)
SELECT sensor_id, hour_start, n_readings,
       round(norm_mean, 4)                AS norm_mean,
       round(norm_std, 4)                 AS norm_std,
       round(norm_max, 4)                 AS norm_max,
       round(norm_min, 4)                 AS norm_min,
       round(norm_max - norm_min, 4)      AS norm_range,
       round(norm_max_jump, 4)            AS norm_max_jump,
       minutes_out_of_range,
       -- rolling context: deviation from the previous 24 hours' mean (window function)
       round(coalesce(norm_mean - avg(norm_mean) OVER (PARTITION BY sensor_id ORDER BY hour_start
                                       ROWS BETWEEN 24 PRECEDING AND 1 PRECEDING), 0), 4) AS dev_from_24h_mean,
       round(coalesce(norm_mean - lag(norm_mean) OVER (PARTITION BY sensor_id ORDER BY hour_start), 0), 4) AS hour_over_hour
FROM hourly;

-- ---------------------------------------------------------------------
-- Rule-based spoilage label (the "teacher" for the supervised model):
-- a batch is SPOILED if its confirmed excursion minutes exceed the
-- product's allowance.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_rule_spoilage_label AS
SELECT batch_id, (excursion_minutes > allowance_minutes) AS rule_spoiled
FROM mv_batch_exposure;

-- ---------------------------------------------------------------------
-- Batch features: journey shape + temperature exposure.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ml_batch_features AS
WITH data_end AS (SELECT max(read_at) AS t FROM sensor_readings),
periods AS (
  SELECT cp.*, least(cp.held_until, (SELECT t FROM data_end)) AS held_until_capped
  FROM v_custody_periods cp
),
journey AS (
  SELECT p.batch_id,
         count(*)                                                    AS n_custody_periods,
         count(*) FILTER (WHERE p.custodian_kind = 'vehicle')        AS n_vehicle_legs,
         coalesce(sum(extract(epoch FROM p.held_until_capped - p.held_from) / 3600.0)
                  FILTER (WHERE p.custodian_kind = 'vehicle'), 0)    AS hours_in_vehicles,
         coalesce(sum(extract(epoch FROM p.held_until_capped - p.held_from) / 3600.0), 0) AS hours_tracked
  FROM periods p
  WHERE p.held_until_capped > p.held_from
  GROUP BY p.batch_id
),
flags AS (
  SELECT batch_id, count(*) FILTER (WHERE NOT condition_ok) AS n_condition_flags
  FROM custody_handoffs GROUP BY batch_id
),
per_leg AS (       -- excursions per vehicle leg (sensor custodian = vehicle)
  SELECT eb.batch_id, s.custodian_id, count(*) AS n
  FROM v_excursion_batches eb
  JOIN excursions e USING (excursion_id)
  JOIN sensors s ON s.sensor_id = e.sensor_id
  JOIN custodians c ON c.custodian_id = s.custodian_id AND c.custodian_kind = 'vehicle'
  GROUP BY eb.batch_id, s.custodian_id
),
leg_max AS (SELECT batch_id, max(n) AS max_excursions_one_leg, sum(n) AS vehicle_excursions FROM per_leg GROUP BY batch_id)
SELECT x.batch_id, x.class_code, b.status,
       b.parent_batch_id IS NOT NULL                                      AS is_child_batch,
       coalesce(j.n_custody_periods, 0)                                   AS n_custody_periods,
       coalesce(j.n_vehicle_legs, 0)                                      AS n_vehicle_legs,
       round(coalesce(j.hours_in_vehicles, 0)::numeric, 2)                AS hours_in_vehicles,
       round(coalesce(j.hours_tracked, 0)::numeric, 2)                    AS hours_tracked,
       coalesce(f.n_condition_flags, 0)                                   AS n_condition_flags,
       x.allowance_minutes,
       x.readings,
       round(((x.avg_temp_c - (tc.min_temp_c + tc.max_temp_c) / 2) / ((tc.max_temp_c - tc.min_temp_c) / 2))::numeric, 4) AS norm_avg_temp,
       round((x.std_temp_c / ((tc.max_temp_c - tc.min_temp_c) / 2))::numeric, 4)                                       AS norm_std_temp,
       round(((x.max_temp_c - tc.max_temp_c) / ((tc.max_temp_c - tc.min_temp_c) / 2))::numeric, 4)                     AS norm_max_over,
       round(((tc.min_temp_c - x.min_temp_c) / ((tc.max_temp_c - tc.min_temp_c) / 2))::numeric, 4)                     AS norm_min_under,
       x.minutes_out_of_range_raw,
       round(x.minutes_out_of_range_raw::numeric / nullif(x.minutes_monitored, 0), 5) AS frac_time_out_of_range,
       x.n_excursions,
       x.excursion_minutes,
       coalesce(l.max_excursions_one_leg, 0)                              AS max_excursions_one_leg,
       coalesce(l.vehicle_excursions, 0)                                  AS vehicle_excursions,
       lbl.rule_spoiled
FROM mv_batch_exposure x
JOIN batches b ON b.batch_id = x.batch_id
JOIN temperature_classes tc ON tc.class_code = x.class_code
JOIN v_rule_spoilage_label lbl ON lbl.batch_id = x.batch_id
LEFT JOIN journey j ON j.batch_id = x.batch_id
LEFT JOIN flags   f ON f.batch_id = x.batch_id
LEFT JOIN leg_max l ON l.batch_id = x.batch_id
WHERE x.readings > 0;

-- ---------------------------------------------------------------------
-- Model outputs
-- ---------------------------------------------------------------------
-- One table for every model output. target_kind says what was scored:
--   'batch'       -> batch_id is set           (Random Forest / logistic regression risk)
--   'sensor_hour' -> sensor_id + hour_start set (Isolation Forest anomaly score)
-- Both targets keep real foreign keys (no polymorphic id column).
-- Model parameters and metrics are kept in docs/ml_results.md, not in the database.
CREATE TABLE ml_predictions (
  prediction_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  model_name       text NOT NULL,
  model_version    text NOT NULL,
  target_kind      text NOT NULL CHECK (target_kind IN ('batch','sensor_hour')),
  batch_id         int  REFERENCES batches,
  sensor_id        int  REFERENCES sensors,
  hour_start       timestamptz,
  score            real NOT NULL,            -- batch: P(spoiled) in [0,1]; sensor_hour: higher = more anomalous
  predicted_label  boolean NOT NULL,
  scored_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (target_kind <> 'batch' OR (batch_id IS NOT NULL AND sensor_id IS NULL AND hour_start IS NULL
                                    AND score BETWEEN 0 AND 1)),
  CHECK (target_kind <> 'sensor_hour' OR (batch_id IS NULL AND sensor_id IS NOT NULL AND hour_start IS NOT NULL))
);
CREATE UNIQUE INDEX ux_pred_batch  ON ml_predictions (model_name, model_version, batch_id)
  WHERE target_kind = 'batch';
CREATE UNIQUE INDEX ux_pred_sensor ON ml_predictions (model_name, model_version, sensor_id, hour_start)
  WHERE target_kind = 'sensor_hour';

-- Latest score per batch per model, next to the rule label and status
CREATE OR REPLACE VIEW v_batch_risk AS
WITH latest AS (
  SELECT DISTINCT ON (s.batch_id, s.model_name) s.batch_id, s.model_name, s.score AS risk_score, s.predicted_label
  FROM ml_predictions s
  WHERE s.target_kind = 'batch'
  ORDER BY s.batch_id, s.model_name, s.scored_at DESC
)
SELECT b.batch_id, b.batch_code, p.name AS product, b.status,
       lbl.rule_spoiled,
       max(l.risk_score)      FILTER (WHERE l.model_name = 'rf_full')  AS risk_rf_full,
       bool_or(l.predicted_label) FILTER (WHERE l.model_name = 'rf_full')  AS pred_rf_full,
       max(l.risk_score)      FILTER (WHERE l.model_name = 'rf_reduced') AS risk_rf_reduced,
       bool_or(l.predicted_label) FILTER (WHERE l.model_name = 'rf_reduced') AS pred_rf_reduced,
       CASE WHEN max(l.risk_score) FILTER (WHERE l.model_name = 'rf_reduced') >= 0.7 THEN 'HIGH'
            WHEN max(l.risk_score) FILTER (WHERE l.model_name = 'rf_reduced') >= 0.4 THEN 'MEDIUM'
            ELSE 'LOW' END AS early_warning_band
FROM batches b
JOIN products p ON p.product_id = b.product_id
LEFT JOIN v_rule_spoilage_label lbl ON lbl.batch_id = b.batch_id
LEFT JOIN latest l ON l.batch_id = b.batch_id
GROUP BY b.batch_id, b.batch_code, p.name, b.status, lbl.rule_spoiled;

-- Sensor-hours the Isolation Forest flagged that the SQL rule did NOT
-- (e.g. sensor glitches, slow drifts) -- useful for the report.
CREATE OR REPLACE VIEW v_ml_only_anomalies AS
SELECT a.sensor_id, a.hour_start, a.score AS anomaly_score, s.class_code, custodian_name(s.custodian_id) AS location
FROM ml_predictions a
JOIN sensors s ON s.sensor_id = a.sensor_id
WHERE a.model_name = 'isolation_forest' AND a.target_kind = 'sensor_hour' AND a.predicted_label
  AND NOT EXISTS (SELECT 1 FROM excursions e
                  WHERE e.sensor_id = a.sensor_id
                    AND tstzrange(e.started_at, e.ended_at) && tstzrange(a.hour_start, a.hour_start + interval '1 hour'));

-- grants for the new objects (05_security ran earlier)
GRANT SELECT ON ml_sensor_hour_features, ml_batch_features, v_rule_spoilage_label, ml_predictions,
               v_batch_risk, v_ml_only_anomalies
      TO cc_inspector, cc_admin;
GRANT INSERT, DELETE ON ml_predictions TO cc_admin;
