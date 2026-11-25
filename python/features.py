#!/usr/bin/env python3
"""
features.py -- pull the SQL-engineered features into pandas.

All feature engineering happens in PostgreSQL (sql/08_ml.sql):
  ml_sensor_hour_features : rolling/window stats per sensor-hour
  ml_batch_features       : time-out-of-range, excursions per leg, journey shape
This module only loads them (plus evaluation labels) and can export CSVs:

  python features.py          # writes python/out/*.csv
"""
import pathlib
import warnings

import pandas as pd

from db import connect

warnings.filterwarnings("ignore", message="pandas only supports SQLAlchemy")
OUT = pathlib.Path(__file__).resolve().parent / "out"
GROUND_TRUTH = OUT / "ground_truth_anomalies.csv"   # written by generate_data.py

SENSOR_FEATURES = ["n_readings", "norm_mean", "norm_std", "norm_max", "norm_min", "norm_range",
                   "norm_max_jump", "minutes_out_of_range", "dev_from_24h_mean", "hour_over_hour"]

BATCH_FEATURES_FULL = ["n_custody_periods", "n_vehicle_legs", "hours_in_vehicles", "hours_tracked",
                       "n_condition_flags", "allowance_minutes", "norm_avg_temp", "norm_std_temp",
                       "norm_max_over", "norm_min_under", "minutes_out_of_range_raw", "frac_time_out_of_range",
                       "n_excursions", "excursion_minutes", "max_excursions_one_leg", "vehicle_excursions",
                       "is_fridge", "is_freezer", "is_ultra", "is_child_batch"]
# "reduced" model: no direct excursion-minute counts -> must infer risk from temperature shape & journey
BATCH_FEATURES_REDUCED = ["n_custody_periods", "n_vehicle_legs", "hours_in_vehicles", "hours_tracked",
                          "n_condition_flags", "allowance_minutes", "norm_avg_temp", "norm_std_temp",
                          "norm_max_over", "norm_min_under", "is_fridge", "is_freezer", "is_ultra",
                          "is_child_batch"]


def load_sensor_hours(conn):
    df = pd.read_sql("SELECT * FROM ml_sensor_hour_features ORDER BY sensor_id, hour_start", conn)
    df["hour_start"] = pd.to_datetime(df["hour_start"], utc=True)
    for c in SENSOR_FEATURES:
        df[c] = df[c].astype(float)
    return df


def load_hour_labels(conn):
    """Hour-level labels: simulation ground truth (by kind, from the generator's CSV) and the SQL rule detector."""
    gt = pd.read_csv(GROUND_TRUTH, parse_dates=["started_at", "ended_at"])
    rows = []
    for r in gt.itertuples():
        hours = pd.date_range(r.started_at.floor("h"), r.ended_at - pd.Timedelta(seconds=1), freq="h")
        rows.extend((r.sensor_id, h, r.kind) for h in hours)
    truth = pd.DataFrame(rows, columns=["sensor_id", "hour_start", "kind"]).drop_duplicates()
    rule = pd.read_sql("""
        SELECT DISTINCT e.sensor_id, h AS hour_start
        FROM excursions e,
             generate_series(date_trunc('hour', e.started_at), e.ended_at - interval '1 second',
                             interval '1 hour') AS h""", conn)
    rule["hour_start"] = pd.to_datetime(rule["hour_start"], utc=True)
    return truth, rule


def load_batch_features(conn):
    df = pd.read_sql("SELECT * FROM ml_batch_features ORDER BY batch_id", conn)
    df["is_fridge"] = (df["class_code"] == "FRIDGE").astype(int)
    df["is_freezer"] = (df["class_code"] == "FREEZER").astype(int)
    df["is_ultra"] = (df["class_code"] == "ULTRA").astype(int)
    df["is_child_batch"] = df["is_child_batch"].astype(int)
    for c in BATCH_FEATURES_FULL:
        df[c] = pd.to_numeric(df[c]).fillna(0.0).astype(float)
    df["rule_spoiled"] = df["rule_spoiled"].astype(bool)
    return df


def main():
    OUT.mkdir(exist_ok=True)
    conn = connect()
    sh = load_sensor_hours(conn)
    truth, rule = load_hour_labels(conn)
    bf = load_batch_features(conn)
    sh.to_csv(OUT / "sensor_hour_features.csv", index=False)
    truth.to_csv(OUT / "hour_truth_labels.csv", index=False)
    rule.to_csv(OUT / "hour_rule_labels.csv", index=False)
    bf.to_csv(OUT / "batch_features.csv", index=False)
    print(f"sensor-hours: {len(sh):,}  truth hours: {len(truth):,}  rule hours: {len(rule):,}  batches: {len(bf)}")
    print(f"wrote CSVs to {OUT}")


if __name__ == "__main__":
    main()
