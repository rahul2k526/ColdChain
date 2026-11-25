# Normalization justification (15-table schema)

A step-by-step UNF -> 1NF -> 2NF -> 3NF/BCNF walkthrough with diagrams is in **Normalization.pdf**; this file
gives the functional dependencies and the design decisions behind them.

## Method

For every table we list the functional dependencies (FDs) that hold in the domain and check:

* **1NF**: atomic attributes, no repeating groups (a shipment's legs are rows in `shipment_legs`; batches in a
  shipment are rows in `shipment_batches`, not an array).
* **2NF**: no non-key attribute depends on part of a composite key.
* **3NF / BCNF**: for every non-trivial FD `X -> A`, `X` is a superkey (BCNF), so there are no transitive
  dependencies.

## Table by table

| Table | Key(s) | Main FDs | Normal form |
|---|---|---|---|
| organizations | org_id; name; license_no | org_id -> kind, name, license, country, phone | BCNF |
| app_users | user_id; username; email | user_id -> full_name, role_code, org_id, is_active | BCNF |
| temperature_classes | class_code | class_code -> min, max, description | BCNF |
| products | product_id; (manufacturer_id, name) | product_id -> manufacturer, name, class, label range, allowance | BCNF |
| batches | batch_id; batch_code | batch_id -> product, parent, quantity, dates, status, closed_at, quarantine fields | BCNF |
| custodians | custodian_id; name; registration_no | custodian_id -> kind, facility attrs, vehicle attrs, org_id | BCNF* |
| shipments | shipment_id; shipment_code | shipment_id -> carrier, origin, destination, planned times, status | BCNF |
| shipment_batches | (shipment_id, batch_id) | all-key relation | BCNF |
| shipment_legs | leg_id; (shipment_id, leg_no) | leg_id -> shipment, leg_no, from, to, vehicle, times | BCNF |
| custody_handoffs | handoff_id; (batch_id, handoff_at) | handoff_id -> batch, leg, from, to, time, recorded_by, condition | BCNF |
| sensors | sensor_id; serial_no | sensor_id -> custodian, class, model, interval | BCNF |
| sensor_readings | (sensor_id, read_at) | key -> temperature, humidity, battery | BCNF |
| excursions | excursion_id | excursion_id -> sensor, start, end, stats, severity | BCNF |
| ledger | block_no; prev_hash; row_hash | block_no -> everything | BCNF |
| ml_predictions | prediction_id | prediction_id -> model, target, score, label | BCNF |

\* `city -> state` would hold in the real world (a transitive dependency). It is kept deliberately: addresses
are descriptive and never updated independently. The fully normalised alternative is `cities(city_id, name, state)`.

## Decisions worth defending

1. **Merging subtypes into one table (custodians, organizations).** Every attribute still depends only on the
   key (`custodian_id -> registration_no` etc.), so the tables stay in BCNF. The price is nullable columns that
   only apply to one kind; CHECK constraints make them mandatory for their kind and NULL for the other. The
   benefit is two fewer tables (each) and a single FK target for "whoever holds the batch".
2. **Kind-correct foreign keys.** Because manufacturers and carriers share `organizations`, a plain FK cannot
   say "must be a carrier". Trigger `trg_org_kind()` checks it for `products`, `shipments`, `app_users`
   and `custodians`.
3. **Derived data is not stored.** `v_excursion_batches` computes exposure from excursions and custody periods;
   storing it would duplicate information that can drift. `excursions.duration_minutes` is a `GENERATED`
   column. The current holder of a batch is derived from its latest handoff (`current_custodian()`).
4. **Quarantine state in `batches`, history in the ledger.** `batch_id -> quarantined_at, quarantine_reason,
   quarantined_by` holds, so the columns belong in `batches`. Past quarantines are immutable events, which is
   exactly what the ledger stores (`QUARANTINE`, `QUARANTINE_RELEASE`).
5. **Product range vs class range.** `products.min/max_temp_c` is not determined by `class_code` (a product may
   be narrower than its class), so it is not a transitive dependency; trigger `products_range_check` enforces
   "inside the class band".
6. **No `carrier_id` in `shipment_legs`.** `leg_id -> shipment_id -> carrier_id` would be transitive; a trigger
   checks that the leg's vehicle belongs to the shipment's carrier instead.
7. **Snapshot columns in `excursions`** (`reading_count`, `min/max_temp_c`) are derivable from readings but are
   evidence sealed in the ledger at detection time; this redundancy is intentional for auditability.
8. **`ledger.payload` is JSONB**: an immutable document copy that is hashed and compared, never queried
   relationally for business logic.

## Anomalies the design prevents

* *Insertion*: a vehicle, sensor or product can exist before any batch uses it.
* *Deletion*: deleting a shipment does not delete its batches (`ON DELETE RESTRICT`; `CASCADE` only for its own
  legs and link rows).
* *Update*: a carrier's name lives in one row of `organizations`; a temperature band in one row of
  `temperature_classes`.
