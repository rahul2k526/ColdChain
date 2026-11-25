-- =====================================================================
-- 07_indexing_partitioning.sql  --  Partitioning + B-tree/BRIN indexes,
--                                   with before/after EXPLAIN ANALYZE.
-- Run with psql AFTER the data load:
--   docker compose exec db psql -U postgres -d coldchain -f /sql/07_indexing_partitioning.sql
-- For a timing table (median of 5 runs) use:  python python/benchmark.py
--
-- Configurations compared (same ~1.7 M rows in each):
--   A  bench_flat            : one heap table, no indexes          (BEFORE)
--   B  bench_flat + B-tree   : (sensor_id, read_at)
--   C  bench_flat + B-tree + BRIN(read_at)
--   D  sensor_readings       : monthly RANGE partitions, PK B-tree per
--                              partition + BRIN(read_at)            (AFTER)
-- Workload:
--   W1 one sensor, one day          (point-range lookup)
--   W2 all sensors, one week, avg   (time-slice aggregate)
--   W3 October out-of-range count   (month scan -> partition pruning)
--   W4 latest reading per sensor    (top-1 per group via LATERAL)
-- =====================================================================
SET search_path = coldchain, public;
\pset pager off
\timing on

\echo '--- 0. Partitions of sensor_readings and their sizes ---'
SELECT c.relname AS partition,
       pg_get_expr(c.relpartbound, c.oid) AS bounds,
       c.reltuples::bigint AS approx_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size
FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'coldchain.sensor_readings'::regclass
ORDER BY c.relname;

-- ---------------------------------------------------------------------
\echo '--- A. BEFORE: un-partitioned heap with NO indexes ---'
DROP TABLE IF EXISTS bench_flat;
CREATE TABLE bench_flat AS SELECT * FROM sensor_readings;
VACUUM ANALYZE bench_flat;
SELECT pg_size_pretty(pg_total_relation_size('bench_flat')) AS bench_flat_size, count(*) AS rows FROM bench_flat;

\echo 'A/W1'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT read_at, temperature_c FROM bench_flat
WHERE sensor_id = 42 AND read_at >= '2026-09-10' AND read_at < '2026-09-11';
\echo 'A/W2'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT sensor_id, avg(temperature_c) FROM bench_flat
WHERE read_at >= '2026-09-01' AND read_at < '2026-09-08' GROUP BY sensor_id;
\echo 'A/W3'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT count(*) FROM bench_flat
WHERE read_at >= '2026-10-01' AND read_at < '2026-11-01' AND temperature_c > 8;
\echo 'A/W4'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT s.sensor_id, r.read_at, r.temperature_c
FROM sensors s CROSS JOIN LATERAL (
  SELECT read_at, temperature_c FROM bench_flat b WHERE b.sensor_id = s.sensor_id
  ORDER BY read_at DESC LIMIT 1) r;

-- ---------------------------------------------------------------------
\echo '--- B. + composite B-tree (sensor_id, read_at) ---'
CREATE INDEX bench_flat_btree ON bench_flat (sensor_id, read_at);
ANALYZE bench_flat;
SELECT pg_size_pretty(pg_relation_size('bench_flat_btree')) AS btree_size;

\echo 'B/W1'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT read_at, temperature_c FROM bench_flat
WHERE sensor_id = 42 AND read_at >= '2026-09-10' AND read_at < '2026-09-11';
\echo 'B/W4'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT s.sensor_id, r.read_at, r.temperature_c
FROM sensors s CROSS JOIN LATERAL (
  SELECT read_at, temperature_c FROM bench_flat b WHERE b.sensor_id = s.sensor_id
  ORDER BY read_at DESC LIMIT 1) r;

-- ---------------------------------------------------------------------
\echo '--- C. + BRIN on read_at (tiny index for time-range scans) ---'
CREATE INDEX bench_flat_brin ON bench_flat USING brin (read_at) WITH (pages_per_range = 32);
ANALYZE bench_flat;
SELECT pg_size_pretty(pg_relation_size('bench_flat_brin')) AS brin_size;

\echo 'C/W2'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT sensor_id, avg(temperature_c) FROM bench_flat
WHERE read_at >= '2026-09-01' AND read_at < '2026-09-08' GROUP BY sensor_id;
\echo 'C/W3'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT count(*) FROM bench_flat
WHERE read_at >= '2026-10-01' AND read_at < '2026-11-01' AND temperature_c > 8;

-- ---------------------------------------------------------------------
\echo '--- D. AFTER: partitioned table (PK B-tree per partition) + BRIN(read_at) ---'
CREATE INDEX IF NOT EXISTS ix_readings_brin_time ON sensor_readings USING brin (read_at) WITH (pages_per_range = 32);
-- partial index: the rare out-of-range readings that dashboards keep asking about
CREATE INDEX IF NOT EXISTS ix_readings_fridge_warm ON sensor_readings (read_at, sensor_id) WHERE temperature_c > 8;
ANALYZE sensor_readings;

\echo 'D/W1 (pruning to the September partition + PK index)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT read_at, temperature_c FROM sensor_readings
WHERE sensor_id = 42 AND read_at >= '2026-09-10' AND read_at < '2026-09-11';
\echo 'D/W2'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT sensor_id, avg(temperature_c) FROM sensor_readings
WHERE read_at >= '2026-09-01' AND read_at < '2026-09-08' GROUP BY sensor_id;
\echo 'D/W3 (only sensor_readings_2026_10 is scanned)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT count(*) FROM sensor_readings
WHERE read_at >= '2026-10-01' AND read_at < '2026-11-01' AND temperature_c > 8;
\echo 'D/W4'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, SUMMARY ON)
SELECT s.sensor_id, r.read_at, r.temperature_c
FROM sensors s CROSS JOIN LATERAL (
  SELECT read_at, temperature_c FROM sensor_readings b WHERE b.sensor_id = s.sensor_id
  ORDER BY read_at DESC LIMIT 1) r;

\echo '--- Partition maintenance is a metadata operation ---'
\echo 'e.g. archive May:  ALTER TABLE sensor_readings DETACH PARTITION sensor_readings_2026_05;'
\echo 'e.g. next month :  SELECT create_month_partitions(DATE ''2027-01-01'', DATE ''2027-02-01'');'

\echo '--- Index sizes ---'
SELECT indexrelid::regclass AS index, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_index WHERE indrelid IN ('bench_flat'::regclass, 'sensor_readings_2026_09'::regclass);

-- keep disk usage down: the benchmark copy is not needed afterwards
DROP TABLE bench_flat;
