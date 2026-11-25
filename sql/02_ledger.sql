-- =====================================================================
-- 02_ledger.sql  --  Tamper-evident, hash-chained ledger ("blockchain in SQL")
--
-- Every block stores prev_hash and
--   row_hash = SHA-256( prev_hash | block_no | event_type | entity_table |
--                       entity_id | payload | created_at(UTC) | created_by )
-- Changing any historic block changes its hash, which no longer matches
-- the prev_hash stored in the next block -> verify_ledger() finds it.
-- =====================================================================
SET search_path = coldchain, public;

CREATE TABLE ledger (
  block_no      bigint      PRIMARY KEY,
  prev_hash     char(64)    NOT NULL UNIQUE CHECK (prev_hash ~ '^[0-9a-f]{64}$'),
  row_hash      char(64)    NOT NULL UNIQUE CHECK (row_hash  ~ '^[0-9a-f]{64}$'),
  event_type    text        NOT NULL CHECK (event_type IN
                ('GENESIS','CUSTODY_HANDOFF','EXCURSION','QUARANTINE','QUARANTINE_RELEASE','ANCHOR')),
  entity_table  text        NOT NULL,
  entity_id     bigint      NOT NULL,
  payload       jsonb       NOT NULL,
  created_at    timestamptz NOT NULL,
  created_by    text        NOT NULL
);
CREATE INDEX ix_ledger_entity ON ledger (entity_table, entity_id);

-- External anchors (optional bonus) are stored as ledger blocks themselves:
-- event_type = 'ANCHOR', payload = {up_to_block, merkle_root, chain_id, tx_hash}.

-- ---------------------------------------------------------------------
-- Canonical hash of one block. Timestamps are rendered in UTC with
-- microseconds so the hash never depends on the session time zone.
-- python/verify_ledger.py re-implements exactly this formula.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_compute_hash(
  p_prev_hash text, p_block_no bigint, p_event_type text, p_entity_table text,
  p_entity_id bigint, p_payload jsonb, p_created_at timestamptz, p_created_by text)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT encode(public.digest(
           concat_ws('|', p_prev_hash, p_block_no::text, p_event_type, p_entity_table,
                     p_entity_id::text, p_payload::text,
                     to_char(p_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                     p_created_by),
           'sha256'), 'hex');
$$;

-- ---------------------------------------------------------------------
-- BEFORE INSERT: assign block_no, link to previous block, compute hash.
-- SECURITY DEFINER so writers need INSERT but not SELECT on the ledger.
-- An advisory lock serialises appends so two concurrent transactions
-- cannot both link to the same previous block (no forks).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_before_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = coldchain, public AS $$
DECLARE
  v_prev_hash text;
  v_prev_no   bigint;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('coldchain.ledger.append'));

  SELECT row_hash, block_no INTO v_prev_hash, v_prev_no
  FROM ledger ORDER BY block_no DESC LIMIT 1;

  IF NOT FOUND THEN
    v_prev_hash := repeat('0', 64);
    v_prev_no   := 0;
  END IF;

  NEW.block_no   := v_prev_no + 1;
  NEW.prev_hash  := v_prev_hash;
  NEW.created_at := clock_timestamp();
  NEW.created_by := coalesce(NEW.created_by, current_user);
  NEW.row_hash   := ledger_compute_hash(NEW.prev_hash, NEW.block_no, NEW.event_type,
                                        NEW.entity_table, NEW.entity_id, NEW.payload,
                                        NEW.created_at, NEW.created_by);
  RETURN NEW;
END $$;

-- Guard (runs as the CALLER, not as definer): only triggers on source tables
-- (pg_trigger_depth() >= 2) may append. Superusers are exempt (genesis block,
-- maintenance). Triggers fire in name order: ledger_a_guard before ledger_hash_chain.
CREATE OR REPLACE FUNCTION ledger_guard()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF pg_trigger_depth() < 2
     AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    RAISE EXCEPTION 'direct inserts into ledger are not allowed; it is written by triggers only'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER ledger_a_guard
  BEFORE INSERT ON ledger
  FOR EACH ROW EXECUTE FUNCTION ledger_guard();

CREATE TRIGGER ledger_hash_chain
  BEFORE INSERT ON ledger
  FOR EACH ROW EXECUTE FUNCTION ledger_before_insert();

-- ---------------------------------------------------------------------
-- Append-only: block UPDATE, DELETE and TRUNCATE.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_block_modification()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'ledger is append-only: % is not allowed (block %)',
        TG_OP, CASE WHEN TG_LEVEL = 'ROW' THEN OLD.block_no::text ELSE 'all' END
    USING ERRCODE = 'insufficient_privilege';
END $$;

CREATE TRIGGER ledger_no_update   BEFORE UPDATE   ON ledger FOR EACH ROW       EXECUTE FUNCTION ledger_block_modification();
CREATE TRIGGER ledger_no_delete   BEFORE DELETE   ON ledger FOR EACH ROW       EXECUTE FUNCTION ledger_block_modification();
CREATE TRIGGER ledger_no_truncate BEFORE TRUNCATE ON ledger FOR EACH STATEMENT EXECUTE FUNCTION ledger_block_modification();

-- Generic guard that makes a source table append-only too.
CREATE OR REPLACE FUNCTION block_modification_generic()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% is append-only: % is not allowed', TG_TABLE_NAME, TG_OP
    USING ERRCODE = 'insufficient_privilege';
END $$;

CREATE TRIGGER handoffs_append_only   BEFORE UPDATE OR DELETE ON custody_handoffs
  FOR EACH ROW EXECUTE FUNCTION block_modification_generic();
CREATE TRIGGER excursions_append_only BEFORE UPDATE OR DELETE ON excursions
  FOR EACH ROW EXECUTE FUNCTION block_modification_generic();

-- ---------------------------------------------------------------------
-- Payload builder. Runs with TimeZone = UTC so timestamps inside the
-- JSON are always "+00:00" regardless of the caller's session.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_payload(p_row anyelement)
RETURNS jsonb LANGUAGE sql STABLE
SET timezone = 'UTC' AS $$
  SELECT to_jsonb(p_row);
$$;

-- ---------------------------------------------------------------------
-- Capture triggers: every insert into a source table appends a block in
-- the SAME transaction (rollback of the handoff = rollback of the block).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_capture()
RETURNS trigger LANGUAGE plpgsql
SET search_path = coldchain, public AS $$
DECLARE
  v_event text;
  v_id    bigint;
BEGIN
  IF TG_TABLE_NAME = 'custody_handoffs' THEN
    v_event := 'CUSTODY_HANDOFF'; v_id := NEW.handoff_id;
  ELSIF TG_TABLE_NAME = 'excursions' THEN
    v_event := 'EXCURSION';       v_id := NEW.excursion_id;
  ELSIF TG_TABLE_NAME = 'batches' THEN          -- fired only when a batch enters/leaves quarantine
    v_id := NEW.batch_id;
    v_event := CASE WHEN NEW.status = 'quarantined' THEN 'QUARANTINE' ELSE 'QUARANTINE_RELEASE' END;
  ELSE
    RAISE EXCEPTION 'ledger_capture() not configured for %', TG_TABLE_NAME;
  END IF;

  INSERT INTO ledger (event_type, entity_table, entity_id, payload, created_by,
                      block_no, prev_hash, row_hash, created_at)          -- last 4 are set by the trigger
  VALUES (v_event, TG_TABLE_NAME, v_id, ledger_payload(NEW), current_user,
          0, repeat('0',64), repeat('0',64), now());
  RETURN NULL;
END $$;

CREATE TRIGGER handoffs_to_ledger AFTER INSERT ON custody_handoffs
  FOR EACH ROW EXECUTE FUNCTION ledger_capture();
CREATE TRIGGER excursions_to_ledger AFTER INSERT ON excursions
  FOR EACH ROW EXECUTE FUNCTION ledger_capture();
CREATE TRIGGER quarantine_to_ledger AFTER UPDATE OF status ON batches
  FOR EACH ROW WHEN ((NEW.status = 'quarantined') IS DISTINCT FROM (OLD.status = 'quarantined'))
  EXECUTE FUNCTION ledger_capture();

-- ---------------------------------------------------------------------
-- verify_ledger(): walk the chain in order and report the FIRST broken
-- block. Three independent checks per block:
--   1. block numbers are contiguous            (detects deleted blocks)
--   2. prev_hash = previous block's row_hash   (detects broken links)
--   3. stored row_hash = recomputed hash       (detects edited content)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION verify_ledger()
RETURNS TABLE (is_valid boolean, blocks_checked bigint, first_broken_block bigint,
               problem text, stored_hash text, recomputed_hash text)
LANGUAGE plpgsql STABLE
SET search_path = coldchain, public AS $$
DECLARE
  r            ledger%ROWTYPE;
  v_expect_no  bigint := 1;
  v_prev_hash  text   := repeat('0', 64);
  v_calc       text;
  v_n          bigint := 0;
BEGIN
  FOR r IN SELECT * FROM ledger ORDER BY block_no LOOP
    v_n := v_n + 1;
    v_calc := ledger_compute_hash(r.prev_hash, r.block_no, r.event_type, r.entity_table,
                                  r.entity_id, r.payload, r.created_at, r.created_by);
    IF r.block_no <> v_expect_no THEN
      RETURN QUERY SELECT false, v_n, v_expect_no,
        format('block(s) %s..%s missing (deleted?)', v_expect_no, r.block_no - 1),
        NULL::text, NULL::text;
      RETURN;
    END IF;
    IF r.prev_hash <> v_prev_hash THEN
      RETURN QUERY SELECT false, v_n, r.block_no,
        'prev_hash does not match row_hash of previous block (chain link broken)',
        r.prev_hash::text, v_prev_hash;
      RETURN;
    END IF;
    IF r.row_hash <> v_calc THEN
      RETURN QUERY SELECT false, v_n, r.block_no,
        'row_hash does not match recomputed hash (block content modified)',
        r.row_hash::text, v_calc;
      RETURN;
    END IF;
    v_prev_hash := r.row_hash;
    v_expect_no := v_expect_no + 1;
  END LOOP;
  RETURN QUERY SELECT true, v_n, NULL::bigint, 'OK: chain intact'::text, v_prev_hash, NULL::text;
END $$;

-- Set-based variant listing EVERY problem (useful after the first fix).
CREATE OR REPLACE FUNCTION verify_ledger_all()
RETURNS TABLE (block_no bigint, problem text)
LANGUAGE sql STABLE
SET search_path = coldchain, public AS $$
  WITH chk AS (
    SELECT l.block_no,
           lag(l.block_no) OVER w AS prev_no,
           lag(l.row_hash) OVER w AS prev_row_hash,
           l.prev_hash, l.row_hash,
           ledger_compute_hash(l.prev_hash, l.block_no, l.event_type, l.entity_table,
                               l.entity_id, l.payload, l.created_at, l.created_by) AS calc
    FROM ledger l
    WINDOW w AS (ORDER BY l.block_no)
  )
  SELECT block_no, 'gap before this block (deleted block)' FROM chk
   WHERE block_no <> coalesce(prev_no, 0) + 1
  UNION ALL
  SELECT block_no, 'broken link (prev_hash mismatch)' FROM chk
   WHERE prev_hash <> coalesce(prev_row_hash, repeat('0',64))
  UNION ALL
  SELECT block_no, 'content modified (row_hash mismatch)' FROM chk
   WHERE row_hash <> calc
  ORDER BY 1;
$$;

-- ---------------------------------------------------------------------
-- Cross-check: does each source row still equal what was sealed in the
-- ledger? Detects tampering of custody_handoffs / excursions themselves.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION audit_source_vs_ledger()
RETURNS TABLE (block_no bigint, entity_table text, entity_id bigint, problem text)
LANGUAGE sql STABLE
SET search_path = coldchain, public
SET timezone = 'UTC' AS $$
  SELECT l.block_no, l.entity_table, l.entity_id,
         CASE WHEN h.handoff_id IS NULL THEN 'source row missing'
              ELSE 'source row differs from sealed payload' END
  FROM ledger l
  LEFT JOIN custody_handoffs h ON h.handoff_id = l.entity_id
  WHERE l.event_type = 'CUSTODY_HANDOFF'
    AND (h.handoff_id IS NULL OR to_jsonb(h) <> l.payload)
  UNION ALL
  SELECT l.block_no, l.entity_table, l.entity_id,
         CASE WHEN e.excursion_id IS NULL THEN 'source row missing'
              ELSE 'source row differs from sealed payload' END
  FROM ledger l
  LEFT JOIN excursions e ON e.excursion_id = l.entity_id
  WHERE l.event_type = 'EXCURSION'
    AND (e.excursion_id IS NULL OR to_jsonb(e) <> l.payload)
  UNION ALL
  SELECT NULL::bigint, 'custody_handoffs', h.handoff_id, 'source row has no ledger block (block deleted or row injected)'
  FROM custody_handoffs h
  WHERE NOT EXISTS (SELECT 1 FROM ledger l WHERE l.event_type = 'CUSTODY_HANDOFF' AND l.entity_id = h.handoff_id)
  UNION ALL
  SELECT NULL::bigint, 'excursions', e.excursion_id, 'source row has no ledger block (block deleted or row injected)'
  FROM excursions e
  WHERE NOT EXISTS (SELECT 1 FROM ledger l WHERE l.event_type = 'EXCURSION' AND l.entity_id = e.excursion_id)
  ORDER BY 1 NULLS FIRST;
$$;

-- ---------------------------------------------------------------------
-- Merkle root over row_hash values (leaves in block order). Pairs are
-- hashed as sha256(left_hex || right_hex); an odd last node is paired
-- with itself (Bitcoin convention). Used for external anchoring.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ledger_merkle_root(p_up_to bigint DEFAULT NULL)
RETURNS text LANGUAGE plpgsql STABLE
SET search_path = coldchain, public AS $$
DECLARE
  lvl  text[];
  nxt  text[];
  i    int;
BEGIN
  SELECT array_agg(row_hash::text ORDER BY block_no) INTO lvl
  FROM ledger WHERE p_up_to IS NULL OR block_no <= p_up_to;
  IF lvl IS NULL THEN RETURN NULL; END IF;
  WHILE array_length(lvl, 1) > 1 LOOP
    nxt := '{}';
    i := 1;
    WHILE i <= array_length(lvl, 1) LOOP
      nxt := nxt || encode(public.digest(lvl[i] || coalesce(lvl[i+1], lvl[i]), 'sha256'), 'hex');
      i := i + 2;
    END LOOP;
    lvl := nxt;
  END LOOP;
  RETURN lvl[1];
END $$;

-- Genesis block
INSERT INTO ledger (event_type, entity_table, entity_id, payload, created_by,
                    block_no, prev_hash, row_hash, created_at)
VALUES ('GENESIS', 'ledger', 0,
        jsonb_build_object('system', 'Cold-Chain Tracker', 'note', 'genesis block'),
        'system', 0, repeat('0',64), repeat('0',64), now());
