-- =====================================================================
-- 01_schema.sql  --  Cold-Chain Tracker: core relational schema (3NF/BCNF)
-- PostgreSQL 16.  Re-runnable: drops and recreates schema "coldchain".
--
-- 15 tables in total:
--   reference : organizations, app_users, temperature_classes, products
--   assets    : batches, custodians, sensors
--   movement  : shipments, shipment_batches, shipment_legs, custody_handoffs
--   telemetry : sensor_readings (partitioned), excursions
--   audit / AI: ledger (02_ledger.sql), ml_predictions (08_ml.sql)
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto   WITH SCHEMA public;  -- digest() for SHA-256
CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;  -- "=" inside GiST exclusion constraints

DROP SCHEMA IF EXISTS coldchain CASCADE;
CREATE SCHEMA coldchain;

-- Every new connection to this database resolves unqualified names in coldchain, works in UTC.
DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I SET search_path = coldchain, public', current_database());
  EXECUTE format('ALTER DATABASE %I SET timezone = %L', current_database(), 'UTC');
END $$;
SET search_path = coldchain, public;
SET timezone = 'UTC';

-- ---------------------------------------------------------------------
-- 1. organizations: manufacturers and carriers share one table
-- ---------------------------------------------------------------------
CREATE TABLE organizations (
  org_id      int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_kind    text NOT NULL CHECK (org_kind IN ('manufacturer','carrier')),
  name        text NOT NULL UNIQUE,
  license_no  text NOT NULL UNIQUE,
  country     text NOT NULL,
  phone       text CHECK (phone ~ '^\+?[0-9 -]{7,20}$'),
  created_at  timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- 2. app_users: application identities (login roles map by username)
--    role is a CHECK list instead of a separate lookup table
-- ---------------------------------------------------------------------
CREATE TABLE app_users (
  user_id    int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  username   text NOT NULL UNIQUE CHECK (username ~ '^[a-z][a-z0-9_]{2,40}$'),
  full_name  text NOT NULL,
  email      text NOT NULL UNIQUE CHECK (email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  role_code  text NOT NULL CHECK (role_code IN ('manufacturer','transporter','inspector','admin')),
  org_id     int  REFERENCES organizations,               -- employer (manufacturers / carriers only)
  is_active  boolean NOT NULL DEFAULT true,
  CHECK ((role_code IN ('manufacturer','transporter')) = (org_id IS NOT NULL))
);

-- ---------------------------------------------------------------------
-- 3. temperature_classes: storage bands (FRIDGE / FREEZER / ULTRA)
-- ---------------------------------------------------------------------
CREATE TABLE temperature_classes (
  class_code   text PRIMARY KEY CHECK (class_code ~ '^[A-Z_]{3,20}$'),
  description  text NOT NULL,
  min_temp_c   numeric(5,2) NOT NULL,
  max_temp_c   numeric(5,2) NOT NULL,
  CHECK (min_temp_c < max_temp_c)
);

-- ---------------------------------------------------------------------
-- 4. products
-- ---------------------------------------------------------------------
CREATE TABLE products (
  product_id             int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  manufacturer_id        int  NOT NULL REFERENCES organizations ON DELETE RESTRICT,
  name                   text NOT NULL,
  product_type           text NOT NULL CHECK (product_type IN ('vaccine','biologic','insulin','antibiotic')),
  class_code             text NOT NULL REFERENCES temperature_classes,
  min_temp_c             numeric(5,2) NOT NULL,          -- product's own label range
  max_temp_c             numeric(5,2) NOT NULL,          -- (may be narrower than its class)
  max_excursion_minutes  int  NOT NULL CHECK (max_excursion_minutes BETWEEN 1 AND 10080),
  doses_per_unit         int  NOT NULL DEFAULT 1 CHECK (doses_per_unit > 0),
  UNIQUE (manufacturer_id, name),
  CHECK (min_temp_c < max_temp_c)
);

-- ---------------------------------------------------------------------
-- 5. batches (lots), incl. genealogy and current quarantine state
--    Quarantine history lives in the ledger (QUARANTINE / QUARANTINE_RELEASE blocks).
-- ---------------------------------------------------------------------
CREATE TABLE batches (
  batch_id           int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  batch_code         text NOT NULL UNIQUE CHECK (batch_code ~ '^[A-Z0-9-]{4,40}$'),
  product_id         int  NOT NULL REFERENCES products ON DELETE RESTRICT,
  parent_batch_id    int  REFERENCES batches ON DELETE RESTRICT,  -- genealogy: split / repack
  quantity           int  NOT NULL CHECK (quantity > 0),
  manufactured_on    date NOT NULL,
  expires_on         date NOT NULL,
  status             text NOT NULL DEFAULT 'active'
                     CHECK (status IN ('active','in_transit','delivered','quarantined',
                                       'split','consumed','destroyed')),
  closed_at          timestamptz,                                  -- when the lot stopped existing physically
  quarantined_at     timestamptz,
  quarantine_reason  text CHECK (length(quarantine_reason) >= 5),
  quarantined_by     int  REFERENCES app_users,
  CHECK (expires_on > manufactured_on),
  CHECK (parent_batch_id IS DISTINCT FROM batch_id),
  CHECK ((status IN ('split','consumed','destroyed')) = (closed_at IS NOT NULL)),
  CHECK ((status = 'quarantined') = (quarantined_at IS NOT NULL)),
  CHECK ((quarantined_at IS NULL) = (quarantine_reason IS NULL)
         AND (quarantined_at IS NULL) = (quarantined_by IS NULL))
);

-- ---------------------------------------------------------------------
-- 6. custodians: every place or vehicle that can hold a batch.
--    One table with a discriminator (custodian_kind); kind-specific
--    columns are NULL for the other kind, enforced by CHECKs.
-- ---------------------------------------------------------------------
CREATE TABLE custodians (
  custodian_id     int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  custodian_kind   text NOT NULL CHECK (custodian_kind IN ('facility','vehicle')),
  name             text NOT NULL UNIQUE,
  -- facility attributes
  facility_type    text CHECK (facility_type IN
                   ('manufacturing_plant','warehouse','distribution_center','hospital','clinic')),
  city             text,
  state            text,
  latitude         numeric(8,5) CHECK (latitude  BETWEEN -90  AND 90),
  longitude        numeric(8,5) CHECK (longitude BETWEEN -180 AND 180),
  -- vehicle attributes
  registration_no  text UNIQUE,
  vehicle_type     text CHECK (vehicle_type IN ('reefer_truck','refrigerated_van','ultra_cold_truck')),
  capacity_units   int  CHECK (capacity_units > 0),
  -- owner: manufacturer for a plant, carrier for a vehicle, NULL otherwise
  org_id           int  REFERENCES organizations ON DELETE RESTRICT,
  CHECK (custodian_kind <> 'facility' OR (facility_type IS NOT NULL AND city IS NOT NULL AND state IS NOT NULL
                                           AND registration_no IS NULL AND vehicle_type IS NULL
                                           AND capacity_units IS NULL)),
  CHECK (custodian_kind <> 'vehicle'  OR (registration_no IS NOT NULL AND vehicle_type IS NOT NULL
                                           AND capacity_units IS NOT NULL AND org_id IS NOT NULL
                                           AND facility_type IS NULL)),
  CHECK (custodian_kind <> 'facility' OR (facility_type = 'manufacturing_plant') = (org_id IS NOT NULL))
);

-- ---------------------------------------------------------------------
-- 7-9. Shipments, their batches (M:N) and legs
-- ---------------------------------------------------------------------
CREATE TABLE shipments (
  shipment_id              int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  shipment_code            text NOT NULL UNIQUE,
  carrier_id               int  NOT NULL REFERENCES organizations,
  origin_facility_id       int  NOT NULL REFERENCES custodians,
  destination_facility_id  int  NOT NULL REFERENCES custodians,
  planned_departure        timestamptz NOT NULL,
  planned_arrival          timestamptz NOT NULL,
  status                   text NOT NULL DEFAULT 'planned'
                           CHECK (status IN ('planned','in_transit','delivered','cancelled')),
  created_by               int  NOT NULL REFERENCES app_users,
  CHECK (origin_facility_id <> destination_facility_id),
  CHECK (planned_arrival > planned_departure)
);

CREATE TABLE shipment_batches (
  shipment_id  int NOT NULL REFERENCES shipments ON DELETE CASCADE,
  batch_id     int NOT NULL REFERENCES batches   ON DELETE RESTRICT,
  PRIMARY KEY (shipment_id, batch_id)
);

CREATE TABLE shipment_legs (
  leg_id            int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  shipment_id       int  NOT NULL REFERENCES shipments ON DELETE CASCADE,
  leg_no            smallint NOT NULL CHECK (leg_no >= 1),
  from_facility_id  int  NOT NULL REFERENCES custodians,
  to_facility_id    int  NOT NULL REFERENCES custodians,
  vehicle_id        int  NOT NULL REFERENCES custodians,
  departed_at       timestamptz,
  arrived_at        timestamptz,
  UNIQUE (shipment_id, leg_no),
  CHECK (from_facility_id <> to_facility_id),
  CHECK (arrived_at IS NULL OR (departed_at IS NOT NULL AND arrived_at > departed_at))
);

-- ---------------------------------------------------------------------
-- 10. Custody handoffs (append-only; mirrored into the hash-chained ledger)
-- ---------------------------------------------------------------------
CREATE TABLE custody_handoffs (
  handoff_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  batch_id           int  NOT NULL REFERENCES batches,
  leg_id             int  REFERENCES shipment_legs,
  from_custodian_id  int  REFERENCES custodians,          -- NULL = released from production / split
  to_custodian_id    int  NOT NULL REFERENCES custodians,
  handoff_at         timestamptz NOT NULL,
  recorded_by        int  NOT NULL REFERENCES app_users,
  condition_ok       boolean NOT NULL DEFAULT true,
  notes              text,
  CHECK (from_custodian_id IS DISTINCT FROM to_custodian_id),
  UNIQUE (batch_id, handoff_at)
);

-- ---------------------------------------------------------------------
-- 11-12. Sensors and the large time-series table (range-partitioned by month)
-- ---------------------------------------------------------------------
CREATE TABLE sensors (
  sensor_id             int  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  serial_no             text NOT NULL UNIQUE,
  custodian_id          int  NOT NULL REFERENCES custodians,
  class_code            text NOT NULL REFERENCES temperature_classes,
  model                 text NOT NULL,
  reading_interval_min  smallint NOT NULL DEFAULT 15 CHECK (reading_interval_min BETWEEN 1 AND 60),
  installed_on          date NOT NULL,
  is_active             boolean NOT NULL DEFAULT true
);
-- one active sensor per storage zone (custodian + temperature class)
CREATE UNIQUE INDEX ux_sensors_active_zone ON sensors (custodian_id, class_code) WHERE is_active;

CREATE TABLE sensor_readings (
  sensor_id      int          NOT NULL REFERENCES sensors,
  read_at        timestamptz  NOT NULL,
  temperature_c  numeric(5,2) NOT NULL CHECK (temperature_c BETWEEN -100 AND 80),
  humidity_pct   numeric(5,2) CHECK (humidity_pct BETWEEN 0 AND 100),
  battery_pct    smallint     CHECK (battery_pct BETWEEN 0 AND 100),
  PRIMARY KEY (sensor_id, read_at)          -- partition key must be part of the PK
) PARTITION BY RANGE (read_at);

-- Helper that creates monthly partitions [from, to) plus a DEFAULT partition.
CREATE OR REPLACE FUNCTION create_month_partitions(p_from date, p_to date)
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  d date := date_trunc('month', p_from)::date;
  n int := 0;
  part text;
BEGIN
  WHILE d < p_to LOOP
    part := format('sensor_readings_%s', to_char(d, 'YYYY_MM'));
    IF to_regclass('coldchain.' || part) IS NULL THEN
      EXECUTE format('CREATE TABLE coldchain.%I PARTITION OF coldchain.sensor_readings
                      FOR VALUES FROM (%L) TO (%L)', part, d, (d + interval '1 month')::date);
      n := n + 1;
    END IF;
    d := (d + interval '1 month')::date;
  END LOOP;
  IF to_regclass('coldchain.sensor_readings_default') IS NULL THEN
    EXECUTE 'CREATE TABLE coldchain.sensor_readings_default PARTITION OF coldchain.sensor_readings DEFAULT';
  END IF;
  RETURN n;
END $$;

SELECT create_month_partitions(DATE '2026-05-01', DATE '2027-01-01');

-- ---------------------------------------------------------------------
-- 13. Excursions (rule-detected). The batches each excursion affected
--     are derived by the view v_excursion_batches (04_views.sql).
-- ---------------------------------------------------------------------
CREATE TABLE excursions (
  excursion_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  sensor_id         int  NOT NULL REFERENCES sensors,
  started_at        timestamptz NOT NULL,          -- first out-of-range reading
  ended_at          timestamptz NOT NULL,          -- exclusive: last out-of-range reading + interval
  duration_minutes  int GENERATED ALWAYS AS ((extract(epoch FROM (ended_at - started_at)) / 60)::int) STORED,
  reading_count     int  NOT NULL CHECK (reading_count > 0),
  min_temp_c        numeric(5,2) NOT NULL,
  max_temp_c        numeric(5,2) NOT NULL,
  direction         text NOT NULL CHECK (direction IN ('high','low','both')),
  severity          text NOT NULL CHECK (severity IN ('minor','major','critical')),
  detected_at       timestamptz NOT NULL DEFAULT now(),
  detected_by       text NOT NULL DEFAULT 'rule:flag_excursions',
  CHECK (ended_at > started_at),
  CHECK (min_temp_c <= max_temp_c),
  -- no two excursions of the same sensor may overlap in time
  EXCLUDE USING gist (sensor_id WITH =, tstzrange(started_at, ended_at) WITH &&)
);

-- ---------------------------------------------------------------------
-- Supporting indexes for foreign keys and common joins
-- (performance indexes on sensor_readings live in 07_indexing_partitioning.sql)
-- ---------------------------------------------------------------------
CREATE INDEX ix_users_org               ON app_users (org_id);
CREATE INDEX ix_products_manufacturer   ON products (manufacturer_id);
CREATE INDEX ix_batches_product         ON batches (product_id);
CREATE INDEX ix_batches_parent          ON batches (parent_batch_id) WHERE parent_batch_id IS NOT NULL;
CREATE INDEX ix_batches_status          ON batches (status);
CREATE INDEX ix_custodians_org          ON custodians (org_id);
CREATE INDEX ix_custodians_kind         ON custodians (custodian_kind, facility_type);
CREATE INDEX ix_shipments_carrier       ON shipments (carrier_id);
CREATE INDEX ix_shipment_batches_batch  ON shipment_batches (batch_id);
CREATE INDEX ix_legs_vehicle            ON shipment_legs (vehicle_id);
CREATE INDEX ix_handoffs_batch_time     ON custody_handoffs (batch_id, handoff_at DESC);
CREATE INDEX ix_handoffs_to             ON custody_handoffs (to_custodian_id, handoff_at);
CREATE INDEX ix_handoffs_leg            ON custody_handoffs (leg_id);
CREATE INDEX ix_sensors_custodian       ON sensors (custodian_id);

-- ---------------------------------------------------------------------
-- Static reference data
-- ---------------------------------------------------------------------
INSERT INTO temperature_classes (class_code, description, min_temp_c, max_temp_c) VALUES
  ('FRIDGE',  'Standard cold chain (most vaccines, insulin)', 2.00,   8.00),
  ('FREEZER', 'Frozen (e.g. varicella, some biologics)',    -25.00, -15.00),
  ('ULTRA',   'Ultra-cold (mRNA vaccines)',                 -90.00, -60.00);
