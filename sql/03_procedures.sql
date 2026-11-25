-- =====================================================================
-- 03_procedures.sql  --  Business-rule triggers, stored functions and
--                        procedures: register_handoff(), split_batch(),
--                        flag_excursions(), quarantine_batch() ...
-- =====================================================================
SET search_path = coldchain, public;

-- ---------------------------------------------------------------------
-- 0. Helpers
-- ---------------------------------------------------------------------

-- Application user mapped to the current database role (NULL if none).
CREATE OR REPLACE FUNCTION app_user_id() RETURNS int
LANGUAGE sql STABLE AS $$
  SELECT user_id FROM coldchain.app_users WHERE username = current_user AND is_active;
$$;

CREATE OR REPLACE FUNCTION app_carrier_id() RETURNS int
LANGUAGE sql STABLE AS $$
  SELECT org_id FROM coldchain.app_users
  WHERE username = current_user AND is_active AND role_code = 'transporter';
$$;

CREATE OR REPLACE FUNCTION app_manufacturer_id() RETURNS int
LANGUAGE sql STABLE AS $$
  SELECT org_id FROM coldchain.app_users
  WHERE username = current_user AND is_active AND role_code = 'manufacturer';
$$;

-- Who is acting? A mapped login role always wins; superusers (bulk
-- loaders, demos) may pass an explicit user id; otherwise -> 'system'.
CREATE OR REPLACE FUNCTION resolve_actor(p_user_id int) RETURNS int
LANGUAGE plpgsql STABLE AS $$
DECLARE v int;
BEGIN
  v := app_user_id();
  IF v IS NOT NULL THEN RETURN v; END IF;
  IF (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    IF p_user_id IS NOT NULL THEN RETURN p_user_id; END IF;
    SELECT user_id INTO v FROM app_users WHERE username = 'system';
    IF v IS NOT NULL THEN RETURN v; END IF;
  END IF;
  RAISE EXCEPTION 'database role % is not mapped to an active application user', current_user
    USING ERRCODE = 'insufficient_privilege';
END $$;

CREATE OR REPLACE FUNCTION custodian_name(p_custodian_id int) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT name FROM coldchain.custodians WHERE custodian_id = p_custodian_id;
$$;

-- Current holder of a batch = receiver of its latest handoff.
CREATE OR REPLACE FUNCTION current_custodian(p_batch_id int) RETURNS int
LANGUAGE sql STABLE AS $$
  SELECT to_custodian_id FROM coldchain.custody_handoffs
  WHERE batch_id = p_batch_id
  ORDER BY handoff_at DESC, handoff_id DESC
  LIMIT 1;
$$;

-- Convenience constructors for the two kinds of custodian.
CREATE OR REPLACE FUNCTION add_facility(p_name text, p_type text, p_city text, p_state text,
                                        p_manufacturer_id int DEFAULT NULL,
                                        p_lat numeric DEFAULT NULL, p_lon numeric DEFAULT NULL)
RETURNS int LANGUAGE sql AS $$
  INSERT INTO coldchain.custodians (custodian_kind, name, facility_type, org_id, city, state, latitude, longitude)
  VALUES ('facility', p_name, p_type, p_manufacturer_id, p_city, p_state, p_lat, p_lon)
  RETURNING custodian_id;
$$;

CREATE OR REPLACE FUNCTION add_vehicle(p_carrier_id int, p_registration text, p_type text, p_capacity int)
RETURNS int LANGUAGE sql AS $$
  INSERT INTO coldchain.custodians (custodian_kind, name, registration_no, vehicle_type, capacity_units, org_id)
  VALUES ('vehicle', 'Vehicle ' || p_registration, p_registration, p_type, p_capacity, p_carrier_id)
  RETURNING custodian_id;
$$;

-- ---------------------------------------------------------------------
-- 1. Cross-row business rules (cannot be expressed as CHECK constraints)
-- ---------------------------------------------------------------------

-- Product label range must lie inside its temperature class range.
CREATE OR REPLACE FUNCTION trg_products_range() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE c temperature_classes%ROWTYPE;
BEGIN
  SELECT * INTO c FROM temperature_classes WHERE class_code = NEW.class_code;
  IF NEW.min_temp_c < c.min_temp_c OR NEW.max_temp_c > c.max_temp_c THEN
    RAISE EXCEPTION 'product range [%,%] lies outside class % range [%,%]',
      NEW.min_temp_c, NEW.max_temp_c, c.class_code, c.min_temp_c, c.max_temp_c;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER products_range_check BEFORE INSERT OR UPDATE ON products
  FOR EACH ROW EXECUTE FUNCTION trg_products_range();

-- organizations hold two kinds; every FK into it must point at the right kind.
CREATE OR REPLACE FUNCTION assert_org_kind(p_org_id int, p_kind text, p_what text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_org_id IS NOT NULL AND NOT EXISTS
     (SELECT 1 FROM coldchain.organizations WHERE org_id = p_org_id AND org_kind = p_kind) THEN
    RAISE EXCEPTION '% must reference a % organization (org_id %)', p_what, p_kind, p_org_id
      USING ERRCODE = 'foreign_key_violation';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION trg_org_kind() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  CASE TG_TABLE_NAME
    WHEN 'products'  THEN PERFORM assert_org_kind(NEW.manufacturer_id, 'manufacturer', 'products.manufacturer_id');
    WHEN 'shipments' THEN PERFORM assert_org_kind(NEW.carrier_id, 'carrier', 'shipments.carrier_id');
    WHEN 'app_users' THEN PERFORM assert_org_kind(NEW.org_id,
                            CASE NEW.role_code WHEN 'manufacturer' THEN 'manufacturer' ELSE 'carrier' END,
                            'app_users.org_id');
    WHEN 'custodians' THEN PERFORM assert_org_kind(NEW.org_id,
                            CASE NEW.custodian_kind WHEN 'facility' THEN 'manufacturer' ELSE 'carrier' END,
                            'custodians.org_id');
  END CASE;
  RETURN NEW;
END $$;
CREATE TRIGGER products_org_kind   BEFORE INSERT OR UPDATE OF manufacturer_id ON products
  FOR EACH ROW EXECUTE FUNCTION trg_org_kind();
CREATE TRIGGER shipments_org_kind  BEFORE INSERT OR UPDATE OF carrier_id ON shipments
  FOR EACH ROW EXECUTE FUNCTION trg_org_kind();
CREATE TRIGGER app_users_org_kind  BEFORE INSERT OR UPDATE OF org_id, role_code ON app_users
  FOR EACH ROW EXECUTE FUNCTION trg_org_kind();
CREATE TRIGGER custodians_org_kind BEFORE INSERT OR UPDATE OF org_id, custodian_kind ON custodians
  FOR EACH ROW EXECUTE FUNCTION trg_org_kind();

-- Shipment endpoints must be facilities.
CREATE OR REPLACE FUNCTION trg_shipment_endpoints() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM custodians c
             WHERE c.custodian_id IN (NEW.origin_facility_id, NEW.destination_facility_id)
               AND c.custodian_kind <> 'facility') THEN
    RAISE EXCEPTION 'shipment origin/destination must be facilities' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER shipments_endpoints_check BEFORE INSERT OR UPDATE OF origin_facility_id, destination_facility_id
  ON shipments FOR EACH ROW EXECUTE FUNCTION trg_shipment_endpoints();

-- Child batch: same product as parent, and children never exceed parent quantity.
CREATE OR REPLACE FUNCTION trg_batches_genealogy() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p batches%ROWTYPE; v_used int;
BEGIN
  IF NEW.parent_batch_id IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO p FROM batches WHERE batch_id = NEW.parent_batch_id;
  IF p.product_id <> NEW.product_id THEN
    RAISE EXCEPTION 'child batch % must have the same product as parent %', NEW.batch_code, p.batch_code;
  END IF;
  SELECT coalesce(sum(quantity), 0) INTO v_used FROM batches
  WHERE parent_batch_id = NEW.parent_batch_id AND batch_id IS DISTINCT FROM NEW.batch_id;
  IF v_used + NEW.quantity > p.quantity THEN
    RAISE EXCEPTION 'children of % would total % units, parent has only %', p.batch_code, v_used + NEW.quantity, p.quantity;
  END IF;
  IF NEW.expires_on > p.expires_on THEN
    RAISE EXCEPTION 'child batch cannot expire after its parent';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER batches_genealogy_check BEFORE INSERT OR UPDATE OF parent_batch_id, quantity, product_id ON batches
  FOR EACH ROW EXECUTE FUNCTION trg_batches_genealogy();

-- A leg's vehicle must belong to the shipment's carrier.
CREATE OR REPLACE FUNCTION trg_legs_vehicle_carrier() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM shipments s JOIN custodians v ON v.org_id = s.carrier_id
                 WHERE s.shipment_id = NEW.shipment_id AND v.custodian_id = NEW.vehicle_id
                   AND v.custodian_kind = 'vehicle') THEN
    RAISE EXCEPTION 'vehicle % does not belong to the carrier of shipment %', NEW.vehicle_id, NEW.shipment_id;
  END IF;
  IF EXISTS (SELECT 1 FROM custodians c WHERE c.custodian_id IN (NEW.from_facility_id, NEW.to_facility_id)
             AND c.custodian_kind <> 'facility') THEN
    RAISE EXCEPTION 'leg endpoints must be facilities';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER legs_vehicle_carrier_check BEFORE INSERT OR UPDATE OF vehicle_id, shipment_id, from_facility_id, to_facility_id ON shipment_legs
  FOR EACH ROW EXECUTE FUNCTION trg_legs_vehicle_carrier();

-- ---------------------------------------------------------------------
-- 2. register_handoff(): the ONLY supported way to move custody.
--    Runs atomically (a function body is one statement -> any RAISE
--    rolls back everything it did). SELECT ... FOR UPDATE on the batch
--    row serialises concurrent handoffs of the same batch.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION register_handoff(
  p_batch_id       int,
  p_from_custodian int,
  p_to_custodian   int,
  p_leg_id         int         DEFAULT NULL,
  p_handoff_at     timestamptz DEFAULT now(),
  p_condition_ok   boolean     DEFAULT true,
  p_notes          text        DEFAULT NULL,
  p_recorded_by    int         DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  v_actor    int := resolve_actor(p_recorded_by);
  v_batch    batches%ROWTYPE;
  v_class    text;
  v_mfr      int;
  v_cur      int;
  v_last_at  timestamptz;
  v_leg      shipment_legs%ROWTYPE;
  v_to_kind  text;
  v_to_type  text;
  v_id       bigint;
BEGIN
  -- (a) lock the batch: a second concurrent handoff waits here
  SELECT * INTO v_batch FROM batches WHERE batch_id = p_batch_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'batch % not found (or not visible to %)', p_batch_id, current_user
      USING ERRCODE = 'no_data_found';
  END IF;
  IF v_batch.status IN ('quarantined','split','consumed','destroyed') THEN
    RAISE EXCEPTION 'batch % is % and cannot change custody', v_batch.batch_code, v_batch.status
      USING ERRCODE = 'check_violation';
  END IF;

  SELECT p.class_code, p.manufacturer_id INTO v_class, v_mfr
  FROM products p WHERE p.product_id = v_batch.product_id;

  -- (b) custodian chain: sender must be the current holder
  SELECT h.to_custodian_id, h.handoff_at INTO v_cur, v_last_at
  FROM custody_handoffs h WHERE h.batch_id = p_batch_id
  ORDER BY h.handoff_at DESC, h.handoff_id DESC LIMIT 1;

  IF NOT FOUND THEN
    IF p_from_custodian IS NOT NULL THEN
      RAISE EXCEPTION 'batch % has no custody history; first handoff must have from_custodian = NULL',
        v_batch.batch_code USING ERRCODE = 'check_violation';
    END IF;
    IF v_batch.parent_batch_id IS NULL THEN
      IF NOT EXISTS (SELECT 1 FROM custodians f WHERE f.custodian_id = p_to_custodian
                     AND f.facility_type = 'manufacturing_plant' AND f.org_id = v_mfr) THEN
        RAISE EXCEPTION 'a new batch must first be received by its manufacturer''s plant'
          USING ERRCODE = 'check_violation';
      END IF;
    ELSIF current_custodian(v_batch.parent_batch_id) IS DISTINCT FROM p_to_custodian THEN
      RAISE EXCEPTION 'split batch % must start where its parent is held', v_batch.batch_code
        USING ERRCODE = 'check_violation';
    END IF;
  ELSE
    IF p_from_custodian IS DISTINCT FROM v_cur THEN
      RAISE EXCEPTION 'custody chain violation: batch % is held by % (id %), not by id %',
        v_batch.batch_code, custodian_name(v_cur), v_cur, p_from_custodian
        USING ERRCODE = 'check_violation';
    END IF;
    IF p_handoff_at <= v_last_at THEN
      RAISE EXCEPTION 'handoff time % must be after previous handoff %', p_handoff_at, v_last_at
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- (c) receiver must have monitored storage for the product's class
  IF NOT EXISTS (SELECT 1 FROM sensors s WHERE s.custodian_id = p_to_custodian
                 AND s.class_code = v_class AND s.is_active) THEN
    RAISE EXCEPTION 'custodian % has no active % storage sensor', custodian_name(p_to_custodian), v_class
      USING ERRCODE = 'check_violation';
  END IF;

  -- (d) if tied to a shipment leg, the handoff must match that leg
  IF p_leg_id IS NOT NULL THEN
    SELECT * INTO v_leg FROM shipment_legs WHERE leg_id = p_leg_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'shipment leg % not found', p_leg_id USING ERRCODE = 'foreign_key_violation';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shipment_batches sb
                   WHERE sb.shipment_id = v_leg.shipment_id AND sb.batch_id = p_batch_id) THEN
      RAISE EXCEPTION 'batch % is not part of shipment %', v_batch.batch_code, v_leg.shipment_id
        USING ERRCODE = 'check_violation';
    END IF;
    IF NOT ((p_from_custodian = v_leg.from_facility_id AND p_to_custodian = v_leg.vehicle_id) OR
            (p_from_custodian = v_leg.vehicle_id       AND p_to_custodian = v_leg.to_facility_id)) THEN
      RAISE EXCEPTION 'handoff % -> % does not match leg % (% -> vehicle % -> %)',
        p_from_custodian, p_to_custodian, p_leg_id,
        v_leg.from_facility_id, v_leg.vehicle_id, v_leg.to_facility_id
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- (e) write the handoff (AFTER INSERT trigger seals it in the ledger)
  INSERT INTO custody_handoffs (batch_id, leg_id, from_custodian_id, to_custodian_id,
                                handoff_at, recorded_by, condition_ok, notes)
  VALUES (p_batch_id, p_leg_id, p_from_custodian, p_to_custodian,
          p_handoff_at, v_actor, p_condition_ok, p_notes)
  RETURNING handoff_id INTO v_id;

  -- (f) keep batch status in step with its location
  SELECT c.custodian_kind, c.facility_type INTO v_to_kind, v_to_type
  FROM custodians c WHERE c.custodian_id = p_to_custodian;

  UPDATE batches
     SET status = CASE WHEN v_to_kind = 'vehicle' THEN 'in_transit'
                       WHEN v_to_type IN ('hospital','clinic') THEN 'delivered'
                       ELSE 'active' END
   WHERE batch_id = p_batch_id;

  RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 3. split_batch(): repack a lot into sub-lots (batch genealogy).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION split_batch(
  p_parent_id   int,
  p_quantities  int[],
  p_split_at    timestamptz DEFAULT now(),
  p_recorded_by int DEFAULT NULL)
RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE
  v_actor  int := resolve_actor(p_recorded_by);
  v_parent batches%ROWTYPE;
  v_holder int;
  v_child  int;
  v_ids    int[] := '{}';
  i        int;
BEGIN
  SELECT * INTO v_parent FROM batches WHERE batch_id = p_parent_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'batch % not found', p_parent_id; END IF;
  IF v_parent.status NOT IN ('active','delivered') THEN
    RAISE EXCEPTION 'batch % is % and cannot be split', v_parent.batch_code, v_parent.status;
  END IF;
  IF array_length(p_quantities, 1) IS NULL OR array_length(p_quantities, 1) < 2 THEN
    RAISE EXCEPTION 'a split needs at least two quantities';
  END IF;
  IF (SELECT sum(q) FROM unnest(p_quantities) q) > v_parent.quantity THEN
    RAISE EXCEPTION 'split quantities exceed parent quantity %', v_parent.quantity;
  END IF;
  v_holder := current_custodian(p_parent_id);
  IF v_holder IS NULL THEN RAISE EXCEPTION 'batch % has no custodian', v_parent.batch_code; END IF;

  FOR i IN 1 .. array_length(p_quantities, 1) LOOP
    INSERT INTO batches (batch_code, product_id, parent_batch_id, quantity,
                         manufactured_on, expires_on, status)
    VALUES (v_parent.batch_code || '-' || chr(64 + i), v_parent.product_id, p_parent_id,
            p_quantities[i], v_parent.manufactured_on, v_parent.expires_on, 'active')
    RETURNING batch_id INTO v_child;
    PERFORM register_handoff(v_child, NULL, v_holder, NULL, p_split_at, true,
                             'created by split of ' || v_parent.batch_code, v_actor);
    v_ids := v_ids || v_child;
  END LOOP;

  UPDATE batches SET status = 'split', closed_at = p_split_at WHERE batch_id = p_parent_id;
  RETURN v_ids;
END $$;

-- ---------------------------------------------------------------------
-- 4. quarantine_batch() / release_quarantine()
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION quarantine_batch(
  p_batch_id    int,
  p_reason      text,
  p_recorded_by int DEFAULT NULL,
  p_include_descendants boolean DEFAULT true)
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  v_actor int := resolve_actor(p_recorded_by);
  v_n     int := 0;
  r       record;
BEGIN
  -- the batch itself plus (optionally) every descendant still in circulation;
  -- rows are locked in batch_id order (consistent lock order -> no deadlocks)
  FOR r IN
    WITH RECURSIVE fam AS (
      SELECT batch_id FROM batches WHERE batch_id = p_batch_id
      UNION ALL
      SELECT b.batch_id FROM batches b JOIN fam f ON b.parent_batch_id = f.batch_id
      WHERE p_include_descendants
    )
    SELECT b.batch_id FROM batches b JOIN fam USING (batch_id)
    WHERE b.status IN ('active','in_transit','delivered')
    ORDER BY b.batch_id
    FOR UPDATE OF b
  LOOP
    -- the AFTER UPDATE trigger quarantine_to_ledger seals this change
    UPDATE batches
       SET status = 'quarantined', quarantined_at = now(),
           quarantine_reason = p_reason, quarantined_by = v_actor
     WHERE batch_id = r.batch_id;
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $$;

CREATE OR REPLACE FUNCTION release_quarantine(
  p_batch_id int, p_note text, p_recorded_by int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  v_actor int := resolve_actor(p_recorded_by);
  v_kind  text; v_type text;
BEGIN
  PERFORM 1 FROM batches WHERE batch_id = p_batch_id AND status = 'quarantined' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'batch % is not quarantined', p_batch_id; END IF;

  SELECT c.custodian_kind, c.facility_type INTO v_kind, v_type
  FROM custodians c WHERE c.custodian_id = current_custodian(p_batch_id);

  -- the ledger block (QUARANTINE_RELEASE) keeps the history; the row keeps only the current state
  UPDATE batches
     SET status = CASE WHEN v_kind = 'vehicle' THEN 'in_transit'
                       WHEN v_type IN ('hospital','clinic') THEN 'delivered'
                       ELSE 'active' END,
         quarantined_at = NULL, quarantine_reason = NULL, quarantined_by = NULL
   WHERE batch_id = p_batch_id;
  RAISE NOTICE 'batch % released by user % (%)', p_batch_id, v_actor, p_note;
END $$;

-- ---------------------------------------------------------------------
-- 5. flag_excursions(): rule-based detector (gaps-and-islands).
--    An excursion = >= p_min_readings consecutive out-of-range readings
--    of one sensor; a data gap > 2 intervals also ends an island.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION flag_excursions(
  p_from            timestamptz DEFAULT '-infinity',
  p_to              timestamptz DEFAULT 'infinity',
  p_min_readings    int         DEFAULT 2,
  p_auto_quarantine boolean     DEFAULT false)
RETURNS TABLE (new_excursions int, batch_links int, batches_quarantined int)
LANGUAGE plpgsql AS $$
DECLARE
  v_new   int := 0;
  v_links int := 0;
  v_q     int := 0;
  rec     record;
BEGIN
  CREATE TEMP TABLE IF NOT EXISTS tmp_new_excursions (excursion_id bigint) ON COMMIT DROP;
  TRUNCATE tmp_new_excursions;

  WITH readings AS (
    SELECT r.sensor_id, r.read_at, r.temperature_c, s.reading_interval_min AS ival,
           tc.min_temp_c AS lo, tc.max_temp_c AS hi,
           (r.temperature_c < tc.min_temp_c OR r.temperature_c > tc.max_temp_c) AS oor
    FROM sensor_readings r
    JOIN sensors s USING (sensor_id)
    JOIN temperature_classes tc USING (class_code)
    WHERE r.read_at >= p_from AND r.read_at < p_to
  ),
  marked AS (
    SELECT *,
           CASE WHEN oor AND (lag(oor) OVER w IS DISTINCT FROM true
                              OR read_at - lag(read_at) OVER w > make_interval(mins => 2 * ival))
                THEN 1 ELSE 0 END AS island_start
    FROM readings
    WINDOW w AS (PARTITION BY sensor_id ORDER BY read_at)
  ),
  numbered AS (
    SELECT *, sum(island_start) OVER (PARTITION BY sensor_id ORDER BY read_at) AS island_no
    FROM marked
  ),
  islands AS (
    SELECT sensor_id, island_no,
           min(read_at) AS started_at,
           max(read_at) + make_interval(mins => max(ival)) AS ended_at,
           count(*)::int AS n,
           min(temperature_c) AS tmin, max(temperature_c) AS tmax,
           bool_or(temperature_c > hi) AS has_high, bool_or(temperature_c < lo) AS has_low,
           max(greatest(temperature_c - hi, lo - temperature_c)) AS peak_dev
    FROM numbered
    WHERE oor
    GROUP BY sensor_id, island_no
    HAVING count(*) >= p_min_readings
  ),
  ins AS (
    INSERT INTO excursions (sensor_id, started_at, ended_at, reading_count, min_temp_c, max_temp_c,
                            direction, severity)
    SELECT sensor_id, started_at, ended_at, n, tmin, tmax,
           CASE WHEN has_high AND has_low THEN 'both' WHEN has_high THEN 'high' ELSE 'low' END,
           CASE WHEN ended_at - started_at >= interval '4 hours' OR peak_dev >= 10 THEN 'critical'
                WHEN ended_at - started_at >= interval '1 hour'  OR peak_dev >= 4  THEN 'major'
                ELSE 'minor' END
    FROM islands
    ORDER BY started_at, sensor_id
    ON CONFLICT DO NOTHING                     -- exclusion constraint: skip already-known excursions
    RETURNING excursion_id
  )
  INSERT INTO tmp_new_excursions SELECT excursion_id FROM ins;
  GET DIAGNOSTICS v_new = ROW_COUNT;

  -- batches affected by the new excursions (derived on the fly by v_excursion_batches)
  SELECT count(*) INTO v_links
  FROM v_excursion_batches eb JOIN tmp_new_excursions t USING (excursion_id);

  -- optional: quarantine every circulating batch whose cumulative exposure exceeds its allowance
  IF p_auto_quarantine THEN
    FOR rec IN
      SELECT b.batch_id, sum(eb.exposure_minutes) AS mins, pr.max_excursion_minutes AS allow
      FROM v_excursion_batches eb
      JOIN batches b   USING (batch_id)
      JOIN products pr USING (product_id)
      WHERE b.status IN ('active','in_transit','delivered')
      GROUP BY b.batch_id, pr.max_excursion_minutes
      HAVING sum(eb.exposure_minutes) > pr.max_excursion_minutes
      ORDER BY b.batch_id
    LOOP
      v_q := v_q + quarantine_batch(rec.batch_id,
               format('auto: cumulative excursion %s min exceeds allowance %s min', rec.mins, rec.allow),
               NULL, false);
    END LOOP;
  END IF;

  RETURN QUERY SELECT v_new, v_links, v_q;
END $$;

-- ---------------------------------------------------------------------
-- 6. Housekeeping procedure (a real PROCEDURE: may COMMIT between steps)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE refresh_dashboards()
LANGUAGE plpgsql AS $$
BEGIN
  REFRESH MATERIALIZED VIEW coldchain.mv_batch_exposure;
  COMMIT;
  REFRESH MATERIALIZED VIEW coldchain.mv_facility_compliance;
  COMMIT;
END $$;

-- Daily job wrapper: detect, link, quarantine, refresh.
CREATE OR REPLACE PROCEDURE nightly_cold_chain_job()
LANGUAGE plpgsql AS $$
DECLARE rec record;
BEGIN
  SELECT * INTO rec FROM flag_excursions(now() - interval '2 days', now(), 2, true);
  RAISE NOTICE 'excursions: % new, % batch links, % quarantined', rec.new_excursions, rec.batch_links, rec.batches_quarantined;
  COMMIT;
  CALL refresh_dashboards();
END $$;
