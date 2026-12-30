# Cold-Chain Tracker — DBMS course project

Vaccine/medicine cold-chain database with a **tamper-evident hash-chained ledger** (blockchain idea, built in
SQL) and **AI anomaly detection** on top. PostgreSQL does most of the work: constraints, triggers, stored
procedures, recursive and window queries, partitioning, RLS, and feature engineering. Python generates the
data, trains the models, and verifies the ledger independently.

| Area | Where |
|---|---|
| Schema (15 tables, 3NF/BCNF), ER diagram, normalization | `sql/01_schema.sql`, `docs/ER_diagram.md`, `docs/normalization.md` |
| Hash-chain ledger, append-only triggers, `verify_ledger()` | `sql/02_ledger.sql` |
| `register_handoff()`, `split_batch()`, `flag_excursions()`, `quarantine_batch()` | `sql/03_procedures.sql` |
| Views + materialized views (dashboards) | `sql/04_views.sql` |
| Roles, GRANT/REVOKE, row-level security + tests | `sql/05_security.sql`, `sql/tests/test_security.sql` |
| 25 advanced queries | `sql/06_queries.sql` |
| Partitioning, B-tree/BRIN/partial indexes, EXPLAIN ANALYZE | `sql/07_indexing_partitioning.sql`, `python/benchmark.py`, `docs/benchmark_results.md` |
| ML features in SQL + result tables/views | `sql/08_ml.sql` |
| Data generator (seeded, 1.7M readings, tamper scenarios; ground truth to `python/out/`) | `python/generate_data.py` |
| Isolation Forest + Random Forest, rule vs ML comparison | `python/features.py`, `python/train_models.py`, `docs/ml_results.md` |
| Independent ledger verifier | `python/verify_ledger.py` |
| Concurrency (race, FOR UPDATE, SERIALIZABLE, deadlock) | `demos/concurrency.md`, `python/concurrency_demo.py` |
| Tamper demo | `demos/tamper_demo.md`, `demos/tamper_demo.sql` |
| Bonus: Merkle root anchored on Ganache | `python/anchor_ganache.py` |
| Ask AI: plain-English questions, permissions enforced by the database | `webapp/ai_copilot.py`, `sql/09_ai_copilot.sql`, `sql/tests/test_ai_copilot.sql` |
| Live map with time replay, per-user trips | `webapp/static/map.js`, `sql/10_live_map.sql`, `sql/tests/test_live_map.sql` |
| Sensor simulator: type readings, see the rules react | `webapp/templates/simulator.html`, `sql/11_sensor_simulator.sql`, `sql/tests/test_sensor_simulator.sql` |
| Web front end: forms, security, validation (Flask) | `webapp/app.py`, `webapp/templates/`, `webapp/ui_tests.py` |
| Report outline, viva Q&A | `docs/report_outline.md`, `docs/viva_questions.md` |
| Report components (PDF): DFD, normalization, forms/security/validation | `docs/DFD.pdf`, `docs/Normalization.pdf`, `docs/Component8.pdf` |

## The 15 tables

| Group | Tables |
|---|---|
| Reference | `organizations` (manufacturers + carriers), `app_users`, `temperature_classes`, `products` |
| Assets | `batches` (incl. genealogy and quarantine state), `custodians` (facilities + vehicles), `sensors` |
| Movement | `shipments`, `shipment_batches`, `shipment_legs`, `custody_handoffs` |
| Telemetry | `sensor_readings` (monthly partitions), `excursions` |
| Audit / AI | `ledger` (also stores QUARANTINE and ANCHOR events), `ml_predictions` |

Derived instead of stored: `v_excursion_batches` (which batches each excursion hit), quarantine history (ledger
blocks), simulation ground truth (`python/out/ground_truth_anomalies.csv`), model metrics (`docs/ml_results.md`).

## Disk space

About **1–1.5 GB** in total: `postgres:16` image ~430 MB, Python packages ~300–400 MB, database with
1.7M readings and indexes ~200–300 MB (the benchmark briefly adds a ~150 MB copy, then drops it), and the optional
Ganache image ~250 MB.

## Prerequisites

* Docker Desktop (or Docker Engine + compose plugin)
* Python 3.11+ (3.12 and 3.13 also work)

## Quick start (about 3 minutes)

```bash
# 1. start PostgreSQL 16 (host port 5433 so it does not clash with a local PostgreSQL)
docker compose up -d db

# 2. Python environment
python -m venv .venv
# Windows: .venv\Scripts\activate      macOS/Linux: source .venv/bin/activate
pip install -r requirements.txt

# 3. schema + data + ML + ledger verification, in one command
cd python
python run_all.py
cd ..

# 4. psql parts: tests, 25 queries, indexing EXPLAIN ANALYZE, tamper demo -> ./outputs/*.txt
bash scripts/run_sql_demos.sh             # Windows: powershell -ExecutionPolicy Bypass -File scripts\run_sql_demos.ps1

# 5. timing table and concurrency demo
cd python
python benchmark.py                       # writes docs/benchmark_results.md
python concurrency_demo.py
```

`run_all.py` drops and recreates the `coldchain` schema each time, so you can re-run it whenever you want a
clean database (same seed, so you get the same data).

## Step by step (what `run_all.py` does)

```bash
# schema, in this order
docker compose exec db psql -U postgres -d coldchain -f /sql/01_schema.sql
docker compose exec db psql -U postgres -d coldchain -f /sql/02_ledger.sql
docker compose exec db psql -U postgres -d coldchain -f /sql/03_procedures.sql
docker compose exec db psql -U postgres -d coldchain -f /sql/04_views.sql
docker compose exec db psql -U postgres -d coldchain -f /sql/05_security.sql
docker compose exec db psql -U postgres -d coldchain -f /sql/08_ml.sql

cd python
python generate_data.py      # ~30-60 s: reference data, journeys via register_handoff(), 1.7M readings,
                             # flag_excursions(auto-quarantine), refresh dashboards
python train_models.py       # ~30 s: Isolation Forest + Random Forest, writes scores + docs/ml_results.md
python verify_ledger.py      # independent hash-chain + Merkle + source audit
```

Expected generator summary:
`483 batches, 712 shipments, 2756 handoffs, 2966 ledger blocks, 207 excursions, 68 batches over allowance`.

## Web front end (Component 8)

```bash
cd webapp
python app.py                 # http://localhost:5000   (uses PGHOST/PGPORT, default localhost:5433)
```

Log in as `mfr_aurora` (register batches, plan shipments), `trans_swiftcold` (record custody handoffs), `insp_ravi`
(quarantine, ledger verification) or `admin_asha` (everything); password `demo123`.
The app connects as the no-privilege role `cc_webapp` and runs every request as `SET ROLE <user>`, so the
database's GRANTs and row-level security apply to the web forms too. Passwords are checked by PostgreSQL.

Automated UI tests (fill the real forms in a headless browser and save screenshots to `webapp/screenshots/`):

```bash
pip install playwright && python -m playwright install chromium
python ui_tests.py            # 16 tests; run while app.py is running
```

## Connection details

| | |
|---|---|
| Host / port | `localhost` / `5433` |
| Database | `coldchain` (schema `coldchain`, set as default `search_path`) |
| Superuser | `postgres` / `postgres` |
| Demo logins (password `demo123`) | `admin_asha`, `insp_ravi`, `mfr_aurora`, `mfr_kestrel`, `trans_swiftcold`, `trans_frostline` |

Interactive shell: `docker compose exec db psql -U postgres -d coldchain`
GUI: pgAdmin/DBeaver on `localhost:5433`. Python scripts read `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`,
`PGDATABASE` if you need different settings.

Try RLS yourself:

```sql
SET ROLE trans_swiftcold;
SELECT count(*), count(DISTINCT carrier_id) FROM shipments;   -- only SwiftCold rows
SELECT * FROM sensor_readings LIMIT 1;                        -- permission denied
RESET ROLE;
```

## Demos for the viva

| Demo | Command |
|---|---|
| Tamper (edit -> pinpointed block) | `docker compose exec db psql -U postgres -d coldchain -f /demos/tamper_demo.sql` |
| Tamper scenarios from Python | `python generate_data.py --tamper edit_payload` -> `python verify_ledger.py` -> `python generate_data.py --untamper` |
| Concurrency | `python concurrency_demo.py` (or by hand with two psql windows: `demos/concurrency.md`) |
| Dashboards | `SELECT * FROM v_at_risk_batches; SELECT * FROM mv_facility_compliance; SELECT * FROM v_batch_risk ORDER BY risk_rf_reduced DESC LIMIT 10;` |
| Ledger feed | `SELECT * FROM v_ledger_feed ORDER BY block_no DESC LIMIT 10;` |
| Bonus anchoring | `docker compose --profile chain up -d ganache`, `pip install web3`, `python anchor_ganache.py`, `python verify_ledger.py --rpc http://localhost:8545` |

## Folder structure

```
docker-compose.yml           PostgreSQL 16 (+ optional Ganache profile)
requirements.txt
sql/
  01_schema.sql              13 core tables, constraints, partitions, reference data
  02_ledger.sql              ledger table, hash chain, triggers, verify functions, Merkle root
  03_procedures.sql          business triggers, register_handoff, split, quarantine, flag_excursions
  04_views.sql               views + materialized views
  05_security.sql            roles, grants, RLS
  06_queries.sql             25 numbered queries
  07_indexing_partitioning.sql  EXPLAIN ANALYZE before/after
  08_ml.sql                  SQL feature views, ml_predictions table, risk views
  tests/test_ledger.sql      L1-L7
  tests/test_security.sql    T1-T13
python/
  db.py                      connection helper
  run_all.py                 one-command pipeline
  generate_data.py           seeded synthetic data + tamper scenarios
  features.py                loads SQL features (and exports CSV)
  train_models.py            Isolation Forest, Random Forest, logistic regression
  verify_ledger.py           independent verifier (+ on-chain anchors)
  benchmark.py               timing table
  concurrency_demo.py        race / locking / SSI / deadlock
  anchor_ganache.py          bonus: Merkle root -> Ethereum tx
demos/  concurrency.md, tamper_demo.md, tamper_demo.sql
docs/   ER_diagram.md, normalization.md, report_outline.md, viva_questions.md, DFD.pdf, Normalization.pdf,
        benchmark_results.md, ml_results.md (both regenerated by the scripts)
scripts/ run_sql_demos.sh, run_sql_demos.ps1
webapp/  app.py (Flask), templates/, static/style.css, ui_tests.py, screenshots/
```

## Live map

The **Live map** page replays every trip on a map of India. Press Play or drag the time slider; **Next problem** jumps to
the next confirmed temperature excursion. Click a marker (or a trip in the list) for its cargo and temperature chart.

* Positions are estimated between stops from the departure and arrival times. There is no GPS data.
* A marker is one trip (shipment leg). Green: in range. Amber: within 10% of a limit, or one odd reading. Red: confirmed
  excursion (at least 2 readings in a row, the same rule as `flag_excursions()`). Grey: no reading, or arrival not recorded.
* Manufacturers and transporters see only their own trips; inspectors and admins see all.
* It needs no internet: the outline is drawn in the page and is simplified, not survey-accurate.
* On a database created before this feature, run `sql/10_live_map.sql` once as `postgres` (no data is changed).

## Sensor simulator

The **Sensor simulator** page stands in for the missing hardware. Choose a batch you hold, type a temperature and a number
of readings (15 minutes apart), and the normal rules react at once.

| Readings out of range | Result |
|---|---|
| none | in range |
| 1 | odd reading, possibly a sensor fault |
| 2 or more in a row | confirmed excursion, sealed in the ledger |
| total time above the product's allowance | batch quarantined, handoff refused until an inspector releases it |

* Only the current holder can add readings: the manufacturer at its own plant, the transporter in its own vehicle.
  Admins can use any batch. The database enforces this, not only the page.
* Typed readings are marked with the user (`sensor_readings.entered_by`); real sensor readings have no user there.
* Every batch in the same vehicle or storage shares the sensor, so all of them are affected.
* Simulated time starts now and runs ahead of the clock (at most 3 days). Later handoffs there follow it.
* The ledger is permanent, so use a new batch for each demo.
* On a database created before this feature, run `sql/11_sensor_simulator.sql` once as `postgres` (existing rows are not changed).

## Ask AI (optional, needs an OpenAI key and internet)

Ask "Which batches are at risk, and why?" on the **Ask AI** page. The AI writes the SQL, but PostgreSQL runs it as the
logged-in user, so a manufacturer and an inspector get different answers to the same question.

The AI's SQL is treated as untrusted. It only runs through `ai_run_select()`: one read-only query under the user's own
role, with row-level security, a time limit and a row limit. It cannot change data, and it cannot switch to another user.

Setup (the key is never stored in this repository):

* set the environment variable `OPENAI_API_KEY`, **or** create `webapp/.env` (ignored by git) containing
  `AI_KEY_FILE=<path of an existing .env file that has OPENAI_API_KEY or LLM_API_KEY>`
* optional: `AI_MODEL` (default `gpt-4o-mini`)
* on a database created before this feature, run `sql/09_ai_copilot.sql` once as `postgres` (no data is changed)

The question, the table descriptions and the rows the user may see are sent to OpenAI. AI answers can be wrong; the page
always shows the SQL and the rows so they can be checked.

## Troubleshooting

* **Port 5433 in use**: change `"5433:5432"` in `docker-compose.yml` and set `PGPORT` to match.
* **`Database already contains data`**: run `python run_all.py` (it recreates the schema) or
  `python run_all.py --schema` and then `python generate_data.py`.
* **Start completely fresh** (deletes the volume): `docker compose down -v && docker compose up -d db`.
* **`A tamper scenario is still active`**: run `python generate_data.py --untamper`.
* Benchmark numbers differ by machine; compare ratios, not milliseconds.
* `bash` on Windows: use Git Bash or WSL, or the provided `.ps1` script.
