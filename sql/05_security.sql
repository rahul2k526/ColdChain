-- =====================================================================
-- 05_security.sql  --  Roles, GRANT/REVOKE and row-level security (RLS)
--
-- Group roles (NOLOGIN):  cc_manufacturer, cc_transporter, cc_inspector, cc_admin
-- Demo login roles map to app_users.username (same name):
--   admin_asha, insp_ravi, mfr_aurora, mfr_kestrel, trans_swiftcold, trans_frostline
-- Password for every demo login: demo123   (development only!)
-- =====================================================================
SET search_path = coldchain, public;

-- ---------------------------------------------------------------------
-- 1. Roles (idempotent: roles are cluster-wide and survive schema drops)
-- ---------------------------------------------------------------------
DO $$
DECLARE
  g text;
  u record;
BEGIN
  FOREACH g IN ARRAY ARRAY['cc_manufacturer','cc_transporter','cc_inspector','cc_admin'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = g) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN', g);
    END IF;
  END LOOP;

  FOR u IN SELECT * FROM (VALUES
      ('admin_asha',      'cc_admin'),
      ('insp_ravi',       'cc_inspector'),
      ('mfr_aurora',      'cc_manufacturer'),
      ('mfr_kestrel',     'cc_manufacturer'),
      ('trans_swiftcold', 'cc_transporter'),
      ('trans_frostline', 'cc_transporter')) AS t(login, grp)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = u.login) THEN
      EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', u.login, 'demo123');
    END IF;
    IF NOT pg_has_role(u.login, u.grp, 'MEMBER') THEN
      EXECUTE format('GRANT %I TO %I', u.grp, u.login);
    END IF;
  END LOOP;
END $$;

DO $$ BEGIN
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin',
                 current_database());
END $$;

-- Web front end (webapp/): connects as the "authenticator" role cc_webapp, which has NO privileges of its
-- own (NOINHERIT) and may only SET ROLE to the demo logins. After a user proves their password, every
-- request runs as   SET LOCAL ROLE <username>   so GRANTs and RLS apply exactly as in psql.
DO $$
DECLARE u text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_webapp') THEN
    CREATE ROLE cc_webapp LOGIN NOINHERIT PASSWORD 'webapp_dev_only';
  END IF;
  FOREACH u IN ARRAY ARRAY['admin_asha','insp_ravi','mfr_aurora','mfr_kestrel','trans_swiftcold','trans_frostline'] LOOP
    IF NOT pg_has_role('cc_webapp', u, 'MEMBER') THEN
      EXECUTE format('GRANT %I TO cc_webapp', u);
    END IF;
  END LOOP;
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO cc_webapp', current_database());
END $$;

-- ---------------------------------------------------------------------
-- 2. Start from zero, then grant the minimum each role needs
-- ---------------------------------------------------------------------
REVOKE ALL ON SCHEMA coldchain FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA coldchain FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA coldchain FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA coldchain FROM PUBLIC;
REVOKE ALL ON ALL PROCEDURES IN SCHEMA coldchain FROM PUBLIC;

GRANT USAGE ON SCHEMA coldchain TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA coldchain TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA coldchain TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;

-- functions reserved for staff / admins
REVOKE EXECUTE ON FUNCTION create_month_partitions(date, date) FROM cc_manufacturer, cc_transporter, cc_inspector;
REVOKE EXECUTE ON FUNCTION add_facility(text, text, text, text, int, numeric, numeric) FROM cc_manufacturer, cc_transporter, cc_inspector;
REVOKE EXECUTE ON FUNCTION add_vehicle(int, text, text, int) FROM cc_manufacturer, cc_transporter, cc_inspector;
REVOKE EXECUTE ON FUNCTION flag_excursions(timestamptz, timestamptz, int, boolean) FROM cc_manufacturer, cc_transporter;
REVOKE EXECUTE ON FUNCTION quarantine_batch(int, text, int, boolean) FROM cc_manufacturer, cc_transporter;
REVOKE EXECUTE ON FUNCTION release_quarantine(int, text, int) FROM cc_manufacturer, cc_transporter;
REVOKE EXECUTE ON FUNCTION verify_ledger(), verify_ledger_all(), audit_source_vs_ledger() FROM cc_manufacturer, cc_transporter;
GRANT  EXECUTE ON PROCEDURE refresh_dashboards(), nightly_cold_chain_job() TO cc_inspector, cc_admin;

-- reference data: readable by everyone
GRANT SELECT ON organizations, app_users, temperature_classes, products, custodians, sensors
      TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;

-- manufacturer: creates own batches, plans outbound shipments, initial custody
GRANT SELECT, INSERT             ON batches, shipments, shipment_batches, shipment_legs, custody_handoffs TO cc_manufacturer;
GRANT UPDATE (status, closed_at) ON batches   TO cc_manufacturer;
GRANT UPDATE (status)            ON shipments TO cc_manufacturer;

-- transporter: sees own shipments, records handoffs, updates leg times
GRANT SELECT                     ON batches, shipments, shipment_batches, shipment_legs TO cc_transporter;
GRANT SELECT, INSERT             ON custody_handoffs TO cc_transporter;
GRANT UPDATE (status)            ON batches   TO cc_transporter;
GRANT UPDATE (departed_at, arrived_at) ON shipment_legs TO cc_transporter;
GRANT UPDATE (status)            ON shipments TO cc_transporter;

-- inspector: read everything, flag excursions, quarantine
GRANT SELECT ON ALL TABLES IN SCHEMA coldchain TO cc_inspector;
GRANT INSERT ON excursions TO cc_inspector;
GRANT UPDATE (status, closed_at, quarantined_at, quarantine_reason, quarantined_by) ON batches TO cc_inspector;

-- admin: full DML (append-only triggers still protect the ledger & handoffs)
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA coldchain TO cc_admin;

-- everyone whose actions are sealed must be able to APPEND to the ledger
-- (the BEFORE INSERT trigger rejects inserts that do not come from a trigger)
GRANT INSERT ON ledger TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
REVOKE UPDATE, DELETE, TRUNCATE ON ledger FROM cc_admin;
REVOKE UPDATE, DELETE, TRUNCATE ON custody_handoffs, excursions FROM cc_admin;

-- security_invoker views: safe for everyone (RLS of the base tables applies to the caller)
GRANT SELECT ON v_custody_periods, v_batch_current_status, v_shipment_overview
      TO cc_manufacturer, cc_transporter, cc_inspector, cc_admin;
GRANT SELECT ON v_carrier_performance, v_excursion_batches TO cc_inspector, cc_admin;

-- materialized views bypass RLS -> staff only
REVOKE ALL ON mv_batch_exposure, mv_facility_compliance, v_at_risk_batches, v_ledger_feed
  FROM cc_manufacturer, cc_transporter;

-- ---------------------------------------------------------------------
-- 3. Row-level security
--    Policies are role-specific (TO ...), so each role's policy graph is
--    acyclic:  legs -> shipments ; batches -> shipment_batches -> shipments
-- ---------------------------------------------------------------------
-- re-runnable: drop existing policies first
DO $$
DECLARE p record;
BEGIN
  FOR p IN SELECT policyname, tablename FROM pg_policies WHERE schemaname = 'coldchain' LOOP
    EXECUTE format('DROP POLICY %I ON coldchain.%I', p.policyname, p.tablename);
  END LOOP;
END $$;

ALTER TABLE shipments        ENABLE ROW LEVEL SECURITY;
ALTER TABLE shipment_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE shipment_legs    ENABLE ROW LEVEL SECURITY;
ALTER TABLE batches          ENABLE ROW LEVEL SECURITY;
ALTER TABLE custody_handoffs ENABLE ROW LEVEL SECURITY;

-- staff see and change everything (still subject to GRANTs)
CREATE POLICY staff_all ON shipments        FOR ALL TO cc_inspector, cc_admin USING (true) WITH CHECK (true);
CREATE POLICY staff_all ON shipment_batches FOR ALL TO cc_inspector, cc_admin USING (true) WITH CHECK (true);
CREATE POLICY staff_all ON shipment_legs    FOR ALL TO cc_inspector, cc_admin USING (true) WITH CHECK (true);
CREATE POLICY staff_all ON batches          FOR ALL TO cc_inspector, cc_admin USING (true) WITH CHECK (true);
CREATE POLICY staff_all ON custody_handoffs FOR ALL TO cc_inspector, cc_admin USING (true) WITH CHECK (true);

-- transporter: only shipments of their own carrier ------------------------
CREATE POLICY transporter_own ON shipments FOR ALL TO cc_transporter
  USING (carrier_id = app_carrier_id())
  WITH CHECK (carrier_id = app_carrier_id());

CREATE POLICY transporter_own ON shipment_batches FOR SELECT TO cc_transporter
  USING (shipment_id IN (SELECT shipment_id FROM shipments));

CREATE POLICY transporter_own ON shipment_legs FOR ALL TO cc_transporter
  USING (shipment_id IN (SELECT shipment_id FROM shipments))
  WITH CHECK (shipment_id IN (SELECT shipment_id FROM shipments));

CREATE POLICY transporter_own ON batches FOR ALL TO cc_transporter
  USING (batch_id IN (SELECT batch_id FROM shipment_batches))
  WITH CHECK (batch_id IN (SELECT batch_id FROM shipment_batches));

CREATE POLICY transporter_read ON custody_handoffs FOR SELECT TO cc_transporter
  USING (batch_id IN (SELECT batch_id FROM batches));
CREATE POLICY transporter_write ON custody_handoffs FOR INSERT TO cc_transporter
  WITH CHECK (batch_id IN (SELECT batch_id FROM batches) AND recorded_by = app_user_id());

-- manufacturer: only batches of their own products --------------------------
CREATE POLICY manufacturer_own ON batches FOR ALL TO cc_manufacturer
  USING (product_id IN (SELECT product_id FROM products WHERE manufacturer_id = app_manufacturer_id()))
  WITH CHECK (product_id IN (SELECT product_id FROM products WHERE manufacturer_id = app_manufacturer_id()));

CREATE POLICY manufacturer_own ON shipment_batches FOR ALL TO cc_manufacturer
  USING (batch_id IN (SELECT batch_id FROM batches))
  WITH CHECK (batch_id IN (SELECT batch_id FROM batches));

CREATE POLICY manufacturer_own ON shipments FOR ALL TO cc_manufacturer
  USING (origin_facility_id IN (SELECT custodian_id FROM custodians
                                WHERE custodian_kind = 'facility' AND org_id = app_manufacturer_id())
         OR shipment_id IN (SELECT shipment_id FROM shipment_batches))
  WITH CHECK (origin_facility_id IN (SELECT custodian_id FROM custodians
                                     WHERE custodian_kind = 'facility' AND org_id = app_manufacturer_id()));

CREATE POLICY manufacturer_own ON shipment_legs FOR ALL TO cc_manufacturer
  USING (shipment_id IN (SELECT shipment_id FROM shipments))
  WITH CHECK (shipment_id IN (SELECT shipment_id FROM shipments));

CREATE POLICY manufacturer_read ON custody_handoffs FOR SELECT TO cc_manufacturer
  USING (batch_id IN (SELECT batch_id FROM batches));
CREATE POLICY manufacturer_write ON custody_handoffs FOR INSERT TO cc_manufacturer
  WITH CHECK (batch_id IN (SELECT batch_id FROM batches) AND recorded_by = app_user_id());
