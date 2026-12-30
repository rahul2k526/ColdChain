-- =====================================================================
-- 11_sensor_simulator.sql  --  "Sensor simulator" page: enter readings by hand
-- in place of the missing hardware, and let the normal rules react.
--
-- * Only the organization holding the batch (or an admin) may add readings.
-- * Typed readings are marked: sensor_readings.entered_by = the user (NULL = a real sensor).
-- * Readings are one interval (15 min) apart and start now, so a long run lies ahead of the real
--   clock. Handoffs at that place follow this simulated clock (trigger at the end), otherwise a
--   handoff "now" would hide readings that were already entered.
-- Re-runnable. Adds one empty column, one index, functions and a trigger; changes no existing row.
-- =====================================================================
SET search_path = coldchain, public;

ALTER TABLE sensor_readings ADD COLUMN IF NOT EXISTS entered_by int REFERENCES app_users;
CREATE INDEX IF NOT EXISTS ix_readings_typed ON sensor_readings (sensor_id, read_at) WHERE entered_by IS NOT NULL;

-- ---------------------------------------------------------------------
-- Internal: where the batch is and which sensor watches it. Raises unless the caller holds the batch.
-- These functions run with their owner's rights, so the caller is identified by the active role
-- (SET ROLE, as the web app does) or else the login name; users cannot switch to a role they lack.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION simulator_zone(p_batch_id int,
  OUT user_id int, OUT sensor_id int, OUT place text, OUT held_from timestamptz, OUT ival interval,
  OUT lo numeric, OUT hi numeric, OUT allowance int, OUT batch_status text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = coldchain, public, pg_temp AS $$
DECLARE
  v_user app_users%ROWTYPE;
  v_org  int;
BEGIN
  SELECT * INTO v_user FROM app_users u
  WHERE u.username = coalesce(nullif(current_setting('role'), 'none'), session_user) AND u.is_active;
  SELECT s.sensor_id, c.name, c.org_id, h.handoff_at, make_interval(mins => s.reading_interval_min),
         tc.min_temp_c, tc.max_temp_c, p.max_excursion_minutes, b.status
    INTO sensor_id, place, v_org, held_from, ival, lo, hi, allowance, batch_status
  FROM batches b
  JOIN products p ON p.product_id = b.product_id
  JOIN LATERAL (SELECT x.to_custodian_id, x.handoff_at FROM custody_handoffs x WHERE x.batch_id = b.batch_id
                ORDER BY x.handoff_at DESC, x.handoff_id DESC LIMIT 1) h ON true
  JOIN custodians c ON c.custodian_id = h.to_custodian_id
  JOIN sensors s    ON s.custodian_id = c.custodian_id AND s.class_code = p.class_code AND s.is_active
  JOIN temperature_classes tc ON tc.class_code = s.class_code
  WHERE b.batch_id = p_batch_id;
  -- same message for "does not exist" and "not yours", so nothing leaks about other companies
  IF NOT FOUND OR NOT coalesce(v_user.role_code = 'admin'
                  OR (v_user.role_code IN ('manufacturer','transporter') AND v_user.org_id = v_org), false) THEN
    RAISE EXCEPTION 'only the current holder of a batch can add readings for it' USING ERRCODE = 'insufficient_privilege';
  END IF;
  user_id := v_user.user_id;
END $$;

-- ---------------------------------------------------------------------
-- What the page shows for one batch: verdict, exposure so far, latest readings in the current place.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION simulator_state(p_batch_id int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = coldchain, public, pg_temp AS $$
DECLARE
  z record;
  v_last record;
  v_readings jsonb;
  v_minutes int;
BEGIN
  SELECT * INTO z FROM simulator_zone(p_batch_id);
  SELECT jsonb_agg(jsonb_build_object('at', to_char(r.read_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon HH24:MI'),
                     'temp', r.temperature_c, 'typed', r.entered_by IS NOT NULL,
                     'bad', r.temperature_c NOT BETWEEN z.lo AND z.hi) ORDER BY r.read_at)
    INTO v_readings
  FROM (SELECT * FROM sensor_readings sr WHERE sr.sensor_id = z.sensor_id AND sr.read_at >= z.held_from
        ORDER BY sr.read_at DESC LIMIT 24) r;
  SELECT sr.temperature_c NOT BETWEEN z.lo AND z.hi AS bad,
         EXISTS (SELECT 1 FROM excursions e WHERE e.sensor_id = z.sensor_id
                 AND sr.read_at >= e.started_at AND sr.read_at < e.ended_at) AS confirmed
    INTO v_last
  FROM sensor_readings sr WHERE sr.sensor_id = z.sensor_id AND sr.read_at >= z.held_from
  ORDER BY sr.read_at DESC LIMIT 1;
  SELECT coalesce(sum(eb.exposure_minutes), 0) INTO v_minutes FROM v_excursion_batches eb WHERE eb.batch_id = p_batch_id;
  RETURN jsonb_build_object('place', z.place, 'lo', z.lo, 'hi', z.hi, 'allowance', z.allowance, 'minutes', v_minutes,
    'readings', coalesce(v_readings, '[]'::jsonb),
    'verdict', CASE WHEN z.batch_status = 'quarantined' THEN 'quarantined'
                    WHEN v_last.bad IS NULL THEN 'none'
                    WHEN NOT v_last.bad THEN 'ok'
                    WHEN v_last.confirmed THEN 'excursion' ELSE 'odd' END);
END $$;

-- ---------------------------------------------------------------------
-- Add readings, then apply the normal rules: excursion check, and quarantine above the allowance.
-- Returns how many batches were quarantined.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION simulate_readings(p_batch_id int, p_temp numeric, p_count int) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = coldchain, public, pg_temp AS $$
DECLARE
  z       record;
  z2      record;
  v_from  timestamptz;
  v_to    timestamptz;
  v_dev   numeric;
  v_n     int := 0;
  rec     record;
BEGIN
  IF p_temp IS NULL OR p_temp NOT BETWEEN -100 AND 80 THEN
    RAISE EXCEPTION 'temperature must be between -100 and 80' USING ERRCODE = 'check_violation';
  END IF;
  IF p_count IS NULL OR p_count NOT BETWEEN 1 AND 24 THEN
    RAISE EXCEPTION 'enter between 1 and 24 readings at a time' USING ERRCODE = 'check_violation';
  END IF;
  -- lock the sensor, then the batch, then look again: a handoff may have happened while we waited
  SELECT * INTO z FROM simulator_zone(p_batch_id);
  PERFORM 1 FROM sensors s WHERE s.sensor_id = z.sensor_id FOR UPDATE;
  PERFORM 1 FROM batches b WHERE b.batch_id = p_batch_id FOR UPDATE;
  SELECT * INTO z2 FROM simulator_zone(p_batch_id);
  IF z2.sensor_id <> z.sensor_id THEN
    RAISE EXCEPTION 'the batch has just been handed over, please reload the page' USING ERRCODE = 'check_violation';
  END IF;
  IF z2.batch_status NOT IN ('active','in_transit','delivered') THEN
    RAISE EXCEPTION 'this batch is %, so no more readings can be added', z2.batch_status USING ERRCODE = 'check_violation';
  END IF;

  -- never before the last handoff at this place: a batch that has left must not be blamed for new readings
  SELECT greatest(date_trunc('second', now()), z2.held_from, max(sr.read_at) + z.ival,
                  (SELECT max(h.handoff_at) FROM custody_handoffs h JOIN sensors s ON s.sensor_id = z.sensor_id
                   WHERE s.custodian_id IN (h.from_custodian_id, h.to_custodian_id))) INTO v_from
  FROM sensor_readings sr WHERE sr.sensor_id = z.sensor_id;
  v_to := v_from + p_count * z.ival;
  IF v_to > now() + interval '3 days' THEN
    RAISE EXCEPTION 'the simulated clock at this place is already 3 days ahead, use another batch or vehicle'
      USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO sensor_readings (sensor_id, read_at, temperature_c, entered_by)
  SELECT z.sensor_id, v_from + i * z.ival, p_temp, z.user_id FROM generate_series(0, p_count - 1) i;

  IF p_temp BETWEEN z.lo AND z.hi THEN RETURN 0; END IF;

  IF EXISTS (SELECT 1 FROM excursions e WHERE e.sensor_id = z.sensor_id AND e.ended_at = v_from) THEN
    -- the sensor was already in a confirmed excursion. Excursions are append-only, so the extra
    -- time is stored as a follow-on record (same severity limits as flag_excursions).
    v_dev := greatest(p_temp - z.hi, z.lo - p_temp);
    INSERT INTO excursions (sensor_id, started_at, ended_at, reading_count, min_temp_c, max_temp_c, direction, severity)
    VALUES (z.sensor_id, v_from, v_to, p_count, p_temp, p_temp, CASE WHEN p_temp > z.hi THEN 'high' ELSE 'low' END,
            CASE WHEN v_to - v_from >= interval '4 hours' OR v_dev >= 10 THEN 'critical'
                 WHEN v_to - v_from >= interval '1 hour'  OR v_dev >= 4  THEN 'major' ELSE 'minor' END);
  ELSE
    PERFORM flag_excursions(v_from - 2 * z.ival, 'infinity', 2, false);      -- the normal rule
  END IF;

  -- quarantine every batch in this storage zone that is now above its allowance
  FOR rec IN
    SELECT b.batch_id, sum(eb.exposure_minutes) AS mins, p.max_excursion_minutes AS allow
    FROM v_excursion_batches eb
    JOIN batches b  ON b.batch_id = eb.batch_id
    JOIN products p ON p.product_id = b.product_id
    WHERE b.status IN ('active','in_transit','delivered')
      AND EXISTS (SELECT 1 FROM v_excursion_batches n JOIN excursions e ON e.excursion_id = n.excursion_id
                  WHERE n.batch_id = b.batch_id AND e.sensor_id = z.sensor_id AND e.ended_at = v_to)
    GROUP BY b.batch_id, p.max_excursion_minutes
    HAVING sum(eb.exposure_minutes) > p.max_excursion_minutes
    ORDER BY b.batch_id
  LOOP
    v_n := v_n + quarantine_batch(rec.batch_id,
             format('auto: cumulative excursion %s min exceeds allowance %s min', rec.mins, rec.allow), NULL, false);
  END LOOP;
  REFRESH MATERIALIZED VIEW mv_batch_exposure;       -- keeps the dashboard's risk list and Ask AI up to date
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------
-- A handoff cannot be earlier than readings already simulated at either place: move it to 3 intervals
-- after the last one. (A gap of more than 2 intervals ends an excursion, so a newly loaded batch
-- starts clean instead of joining a problem that happened before it arrived.)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION follow_simulated_clock() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = coldchain, public, pg_temp AS $$
BEGIN
  SELECT greatest(NEW.handoff_at, max(r.read_at + make_interval(mins => 3 * s.reading_interval_min))) INTO NEW.handoff_at
  FROM batches b
  JOIN products p ON p.product_id = b.product_id
  JOIN sensors s  ON s.class_code = p.class_code AND s.custodian_id IN (NEW.from_custodian_id, NEW.to_custodian_id)
  JOIN sensor_readings r ON r.sensor_id = s.sensor_id AND r.entered_by IS NOT NULL
                        AND r.read_at > NEW.handoff_at - interval '1 hour' AND r.read_at < now() + interval '4 days'
  WHERE b.batch_id = NEW.batch_id AND NEW.handoff_at > now() - interval '8 days';
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS handoffs_follow_simulated_clock ON custody_handoffs;
CREATE TRIGGER handoffs_follow_simulated_clock BEFORE INSERT ON custody_handoffs
  FOR EACH ROW EXECUTE FUNCTION follow_simulated_clock();

REVOKE ALL ON FUNCTION simulator_zone(int), simulator_state(int), simulate_readings(int, numeric, int),
                       follow_simulated_clock() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION simulator_state(int), simulate_readings(int, numeric, int)
  TO cc_manufacturer, cc_transporter, cc_admin;
