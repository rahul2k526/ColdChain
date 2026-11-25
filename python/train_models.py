#!/usr/bin/env python3
"""
train_models.py -- the AI add-on.

Part A  Sensor anomaly detection (unsupervised)
        Isolation Forest on SQL-engineered sensor-hour features, compared with the
        pure-SQL rule detector (flag_excursions) against the simulation's ground truth.

Part B  Spoilage-risk classification (supervised)
        Random Forest trained on the rule-based SQL label (v_rule_spoilage_label):
          rf_full     : all features, including the excursion minutes the rule uses
          rf_reduced  : no direct exposure counts -> must infer risk from temperature
                        shape and journey features
        plus a logistic-regression baseline. Out-of-fold probabilities are written
        back to ml_predictions and surfaced through the v_batch_risk view.

Writes docs/ml_results.md with all metrics.
"""
import json
import pathlib
import time

import numpy as np
import pandas as pd
from psycopg2.extras import execute_values
from sklearn.ensemble import IsolationForest, RandomForestClassifier
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import f1_score, precision_score, recall_score, roc_auc_score
from sklearn.model_selection import StratifiedKFold, cross_val_predict
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

from db import connect
from features import (BATCH_FEATURES_FULL, BATCH_FEATURES_REDUCED, SENSOR_FEATURES, load_batch_features,
                      load_hour_labels, load_sensor_hours)

VERSION = "v1"
SEED = 42
IF_CONTAMINATION = 0.006       # expected share of anomalous sensor-hours (documented assumption)
DOCS = pathlib.Path(__file__).resolve().parent.parent / "docs" / "ml_results.md"


def prf(y_true, y_pred):
    y_true, y_pred = np.asarray(y_true, bool), np.asarray(y_pred, bool)
    tp = int((y_true & y_pred).sum())
    fp = int((~y_true & y_pred).sum())
    fn = int((y_true & ~y_pred).sum())
    return {"precision": round(precision_score(y_true, y_pred, zero_division=0), 3),
            "recall": round(recall_score(y_true, y_pred, zero_division=0), 3),
            "f1": round(f1_score(y_true, y_pred, zero_division=0), 3), "tp": tp, "fp": fp, "fn": fn}


RUNS = {}                                       # model params + metrics -> out/model_runs.json


def register_run(cur, name, params, metrics):
    """Replace this model version's previous predictions and remember its params/metrics."""
    cur.execute("DELETE FROM ml_predictions WHERE model_name=%s AND model_version=%s", (name, VERSION))
    RUNS[name] = {"version": VERSION, "params": params, "metrics": metrics}


# --------------------------------------------------------------------------
def part_a(conn, report):
    t = time.time()
    sh = load_sensor_hours(conn)
    truth, rule = load_hour_labels(conn)
    key = lambda d: pd.MultiIndex.from_frame(d[["sensor_id", "hour_start"]])
    idx = key(sh)
    sh["gt_excursion"] = idx.isin(key(truth[truth.kind == "excursion"]))
    sh["gt_any"] = idx.isin(key(truth))
    sh["rule"] = idx.isin(key(rule))

    X = sh[SENSOR_FEATURES].to_numpy()
    params = {"n_estimators": 200, "contamination": IF_CONTAMINATION, "random_state": SEED,
              "features": SENSOR_FEATURES}
    iso = IsolationForest(n_estimators=200, contamination=IF_CONTAMINATION, random_state=SEED, n_jobs=-1)
    iso.fit(X)
    sh["if_score"] = -iso.score_samples(X)              # higher = more anomalous
    sh["if_pred"] = iso.predict(X) == -1
    sh["either"] = sh["rule"] | sh["if_pred"]

    rows = []
    for truth_col, truth_name in (("gt_excursion", "true thermal excursions"), ("gt_any", "any injected anomaly")):
        for det, det_name in (("rule", "SQL rule (flag_excursions)"), ("if_pred", "Isolation Forest"),
                              ("either", "Rule OR Isolation Forest")):
            m = prf(sh[truth_col], sh[det])
            rows.append({"ground truth": truth_name, "detector": det_name, **m})
    res = pd.DataFrame(rows)

    kinds = []
    for kind in ["excursion", "drift", "sensor_glitch", "outage"]:
        k_idx = idx.isin(key(truth[truth.kind == kind]))
        n = int(k_idx.sum())
        if n:
            kinds.append({"anomaly kind": kind, "sensor-hours": n,
                          "rule recall": round(sh.loc[k_idx, "rule"].mean(), 3),
                          "IF recall": round(sh.loc[k_idx, "if_pred"].mean(), 3)})
    kinds = pd.DataFrame(kinds)

    cur = conn.cursor()
    metrics = {r["detector"] + " vs " + r["ground truth"]: {k: r[k] for k in ("precision", "recall", "f1")}
               for r in rows}
    register_run(cur, "isolation_forest", params, metrics)
    flagged = sh[sh["if_pred"]]
    execute_values(cur, """INSERT INTO ml_predictions (model_name, model_version, target_kind, sensor_id,
                                                      hour_start, score, predicted_label) VALUES %s""",
                   [("isolation_forest", VERSION, "sensor_hour", int(r.sensor_id), r.hour_start,
                     float(r.if_score), True) for r in flagged.itertuples()], page_size=5000)
    conn.commit()

    print(f"Part A ({time.time() - t:.0f}s): {len(sh):,} sensor-hours, IF flagged {int(sh.if_pred.sum()):,}")
    print(res.to_string(index=False))
    print(kinds.to_string(index=False))

    report.append("## Part A -- Sensor anomaly detection: SQL rule vs Isolation Forest\n")
    report.append(f"* Unit of evaluation: one **sensor-hour** ({len(sh):,} in total, built by "
                  "`ml_sensor_hour_features` in SQL).")
    report.append(f"* Ground truth comes from `out/ground_truth_anomalies.csv` (written by the generator, never seen by "
                  f"either detector). Ground-truth positive sensor-hours: {int(sh.gt_any.sum()):,} "
                  f"(true excursions: {int(sh.gt_excursion.sum()):,}).")
    report.append(f"* Isolation Forest: 200 trees, contamination = {IF_CONTAMINATION} (assumed anomaly share), "
                  f"features: {', '.join(SENSOR_FEATURES)}.\n")
    report.append(res.to_markdown(index=False))
    report.append("\n**Recall by anomaly type** (which detector notices which problem):\n")
    report.append(kinds.to_markdown(index=False))
    report.append("")
    return res, kinds


# --------------------------------------------------------------------------
def part_b(conn, report):
    t = time.time()
    df = load_batch_features(conn)
    y = df["rule_spoiled"].to_numpy()
    cv = StratifiedKFold(n_splits=5, shuffle=True, random_state=SEED)
    cur = conn.cursor()
    rows, importances = [], {}

    models = {
        "rf_full": (BATCH_FEATURES_FULL, RandomForestClassifier(
            n_estimators=300, min_samples_leaf=2, class_weight="balanced", random_state=SEED, n_jobs=-1)),
        "rf_reduced": (BATCH_FEATURES_REDUCED, RandomForestClassifier(
            n_estimators=300, min_samples_leaf=2, class_weight="balanced", random_state=SEED, n_jobs=-1)),
        "logreg_reduced": (BATCH_FEATURES_REDUCED, make_pipeline(
            StandardScaler(), LogisticRegression(class_weight="balanced", max_iter=2000))),
    }
    for name, (feats, model) in models.items():
        X = df[feats].to_numpy()
        proba = cross_val_predict(model, X, y, cv=cv, method="predict_proba")[:, 1]
        pred = proba >= 0.5
        m = prf(y, pred)
        m["roc_auc"] = round(roc_auc_score(y, proba), 3)
        rows.append({"model": name, "features": len(feats), **m})
        model.fit(X, y)
        if hasattr(model, "feature_importances_"):
            importances[name] = sorted(zip(feats, model.feature_importances_), key=lambda x: -x[1])[:6]
        register_run(cur, name, {"features": feats, "cv": "stratified 5-fold, out-of-fold scores",
                                 "model": type(model).__name__}, m)
        execute_values(cur, """INSERT INTO ml_predictions (model_name, model_version, target_kind, batch_id,
                                                          score, predicted_label) VALUES %s""",
                       [(name, VERSION, "batch", int(b), round(float(p), 5), bool(p >= 0.5))
                        for b, p in zip(df["batch_id"], proba)])
    conn.commit()
    res = pd.DataFrame(rows)
    print(f"\nPart B ({time.time() - t:.0f}s): {len(df)} batches, {int(y.sum())} rule-positive")
    print(res.to_string(index=False))

    report.append("## Part B -- Spoilage-risk classifier trained on the SQL rule label\n")
    report.append(f"* {len(df)} batches with sensor coverage; label `rule_spoiled` = confirmed excursion minutes "
                  f"> product allowance (`v_rule_spoilage_label`). Positives: {int(y.sum())} "
                  f"({100 * y.mean():.1f} %).")
    report.append("* Metrics are **out-of-fold** (stratified 5-fold CV); the same out-of-fold probabilities are "
                  "written to `ml_predictions` so no batch is scored by a model that saw its label.\n")
    report.append(res.to_markdown(index=False))
    for name, imp in importances.items():
        report.append(f"\nTop features ({name}): " + ", ".join(f"`{f}` {v:.2f}" for f, v in imp))
    report.append("")
    return res


def main():
    conn = connect()
    report = ["# ML results (generated by `python/train_models.py`)\n",
              f"Model version `{VERSION}`, seed {SEED}. Re-running the pipeline reproduces these numbers.\n"]
    a, kinds = part_a(conn, report)
    b = part_b(conn, report)

    rule_exc = a[(a.detector.str.startswith("SQL")) & (a["ground truth"] == "true thermal excursions")].iloc[0]
    if_exc = a[(a.detector == "Isolation Forest") & (a["ground truth"] == "true thermal excursions")].iloc[0]
    rule_any = a[(a.detector.str.startswith("SQL")) & (a["ground truth"] == "any injected anomaly")].iloc[0]
    if_any = a[(a.detector == "Isolation Forest") & (a["ground truth"] == "any injected anomaly")].iloc[0]
    full = b[b.model == "rf_full"].iloc[0]
    red = b[b.model == "rf_reduced"].iloc[0]
    report.append("## Discussion\n")
    report.append(
        f"1. **For spec-defined excursions the SQL rule wins** (precision {rule_exc.precision}, recall "
        f"{rule_exc.recall}) versus Isolation Forest (precision {if_exc.precision}, recall {if_exc.recall}). "
        "The rule encodes the regulatory definition exactly; an unsupervised model can only approximate it.")
    report.append(
        f"2. **For 'anything unusual' the picture changes**: against all injected anomalies the rule's recall "
        f"drops to {rule_any.recall} because it is blind by design to single-reading sensor glitches and to "
        f"in-range drifts, while Isolation Forest reaches recall {if_any.recall}. The two are complementary: "
        "the rule decides compliance, the model points maintenance teams at failing sensors and compressors "
        "(see `v_ml_only_anomalies`).")
    report.append(
        f"3. **rf_full reproduces the rule almost perfectly** (F1 {full.f1}, AUC {full.roc_auc}) -- expected, because "
        "its inputs contain the excursion minutes the label is computed from (label leakage). It is a sanity "
        f"check, not a discovery. **rf_reduced** (F1 {red.f1}, AUC {red.roc_auc}) shows how much risk can be "
        "inferred from temperature shape and journey alone, which is what a real early-warning model would use.")
    report.append(
        "4. Limitations: synthetic data, labels produced by a rule (the model can never beat its teacher on the "
        "teacher's own definition), small batch sample; contamination for Isolation Forest is an assumption.")
    DOCS.write_text("\n".join(report) + "\n", encoding="utf-8")
    out = pathlib.Path(__file__).resolve().parent / "out"
    out.mkdir(exist_ok=True)
    (out / "model_runs.json").write_text(json.dumps(RUNS, indent=2, default=str), encoding="utf-8")
    print(f"\nwrote {DOCS}")


if __name__ == "__main__":
    main()
