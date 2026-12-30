#!/usr/bin/env python3
"""
run_all.py -- one-command, cross-platform pipeline (Windows/macOS/Linux).

  python run_all.py            # schema + data + ML + ledger check (everything)
  python run_all.py --schema   # (re)create schema only: 01,02,03,04,05,08,09,10,11
  python run_all.py --data     # schema + synthetic data
  python run_all.py --no-ml    # everything except model training

Requires the database from docker-compose.yml to be running
(docker compose up -d db). Connection settings: see db.py.
"""
import argparse
import pathlib
import subprocess
import sys
import time

from db import connect

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCHEMA_FILES = ["01_schema.sql", "02_ledger.sql", "03_procedures.sql", "04_views.sql",
                "05_security.sql", "08_ml.sql", "09_ai_copilot.sql", "10_live_map.sql",
                "11_sensor_simulator.sql"]


def apply_sql(files):
    conn = connect(autocommit=True)
    cur = conn.cursor()
    for name in files:
        t = time.time()
        sql = (ROOT / "sql" / name).read_text(encoding="utf-8")
        cur.execute(sql)
        print(f"  applied {name:<24} {time.time() - t:5.1f}s")
    conn.close()


def run_py(script, *args):
    print(f"\n>>> python {script} {' '.join(args)}")
    rc = subprocess.call([sys.executable, str(ROOT / "python" / script), *args], cwd=ROOT / "python")
    if rc != 0:
        sys.exit(f"{script} failed with exit code {rc}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--schema", action="store_true", help="only (re)create the schema")
    ap.add_argument("--data", action="store_true", help="schema + data, no ML")
    ap.add_argument("--no-ml", action="store_true")
    a = ap.parse_args()

    print(">>> Creating schema")
    apply_sql(SCHEMA_FILES)
    if a.schema:
        return
    run_py("generate_data.py")
    if a.data or a.no_ml:
        run_py("verify_ledger.py")
        return
    run_py("train_models.py")
    run_py("verify_ledger.py")
    print("\nAll done. Next: run sql/06_queries.sql, sql/07_indexing_partitioning.sql and the tests (see README).")


if __name__ == "__main__":
    main()
