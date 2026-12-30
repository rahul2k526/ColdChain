# Windows PowerShell version of run_sql_demos.sh
#   powershell -ExecutionPolicy Bypass -File scripts\run_sql_demos.ps1
# psql prints NOTICE lines (PASS ...) on stderr; Windows PowerShell 5.1 would treat those as errors,
# so each run goes through cmd.exe, which redirects stdout+stderr into the output file.
Set-Location (Join-Path $PSScriptRoot "..")
New-Item -ItemType Directory -Force -Path outputs | Out-Null

$jobs = @(
  @("/sql/tests/test_ledger.sql",        "test_ledger"),
  @("/sql/tests/test_security.sql",      "test_security"),
  @("/sql/tests/test_ai_copilot.sql",    "test_ai_copilot"),
  @("/sql/tests/test_live_map.sql",      "test_live_map"),
  @("/sql/tests/test_sensor_simulator.sql", "test_sensor_simulator"),
  @("/sql/06_queries.sql",               "queries"),
  @("/sql/07_indexing_partitioning.sql", "indexing_explain"),
  @("/demos/tamper_demo.sql",            "tamper_demo")
)
foreach ($j in $jobs) {
  Write-Host ">>> $($j[0])"
  cmd /c "docker compose exec -T db psql -U postgres -d coldchain -f $($j[0]) > outputs\$($j[1]).txt 2>&1"
  if ($LASTEXITCODE -ne 0 -and $j[1] -ne "tamper_demo") { Write-Host "FAILED, see outputs\$($j[1]).txt"; exit 1 }
}
Select-String -Path outputs\test_ledger.txt, outputs\test_security.txt, outputs\test_ai_copilot.txt, outputs\test_live_map.txt, outputs\test_sensor_simulator.txt -Pattern "PASS|FAIL" | ForEach-Object { $_.Line }
Write-Host "Outputs written to .\outputs\"
