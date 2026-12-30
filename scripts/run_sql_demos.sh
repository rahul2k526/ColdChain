#!/usr/bin/env bash
# Runs the psql-based parts (queries, indexing benchmark, tests, tamper demo) inside the db container
# and saves each output to ./outputs/. Usage:  bash scripts/run_sql_demos.sh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p outputs
PSQL="docker compose exec -T db psql -U postgres -d coldchain"

run() {  # $1 = file inside container, $2 = output name
  echo ">>> $1"
  $PSQL -f "$1" > "outputs/$2.txt" 2>&1 || { echo "FAILED, see outputs/$2.txt"; exit 1; }
}

run /sql/tests/test_ledger.sql            test_ledger
run /sql/tests/test_security.sql          test_security
run /sql/tests/test_ai_copilot.sql        test_ai_copilot
run /sql/tests/test_live_map.sql          test_live_map
run /sql/tests/test_sensor_simulator.sql  test_sensor_simulator
run /sql/06_queries.sql                   queries
run /sql/07_indexing_partitioning.sql     indexing_explain
run /demos/tamper_demo.sql                tamper_demo

grep -h "PASS\|FAIL" outputs/test_ledger.txt outputs/test_security.txt outputs/test_ai_copilot.txt outputs/test_live_map.txt outputs/test_sensor_simulator.txt | sed 's/^psql:[^ ]* //'
echo "Outputs written to ./outputs/"
