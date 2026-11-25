# ER diagram (15 tables)

Paste the block into <https://mermaid.live> (or view this file on GitHub) to render it.

```mermaid
erDiagram
    ORGANIZATIONS ||--o{ PRODUCTS : "manufactures"
    ORGANIZATIONS ||--o{ CUSTODIANS : "owns plant / operates vehicle"
    ORGANIZATIONS ||--o{ SHIPMENTS : "carries"
    ORGANIZATIONS ||--o{ APP_USERS : employs
    TEMPERATURE_CLASSES ||--o{ PRODUCTS : "stored as"
    TEMPERATURE_CLASSES ||--o{ SENSORS : "monitors zone"
    PRODUCTS ||--o{ BATCHES : "produced as"
    BATCHES |o--o{ BATCHES : "split into (genealogy)"
    APP_USERS |o--o{ BATCHES : quarantines

    SHIPMENTS ||--|{ SHIPMENT_LEGS : "consists of"
    SHIPMENTS ||--|{ SHIPMENT_BATCHES : carries
    BATCHES ||--o{ SHIPMENT_BATCHES : "travels in"
    CUSTODIANS ||--o{ SHIPMENTS : "origin / destination"
    CUSTODIANS ||--o{ SHIPMENT_LEGS : "from / to / vehicle"
    APP_USERS ||--o{ SHIPMENTS : creates

    BATCHES ||--o{ CUSTODY_HANDOFFS : "changes hands"
    CUSTODIANS ||--o{ CUSTODY_HANDOFFS : "from / to"
    SHIPMENT_LEGS |o--o{ CUSTODY_HANDOFFS : during
    APP_USERS ||--o{ CUSTODY_HANDOFFS : records

    CUSTODIANS ||--o{ SENSORS : "has installed"
    SENSORS ||--o{ SENSOR_READINGS : "logs (partitioned by month)"
    SENSORS ||--o{ EXCURSIONS : "detected on"

    BATCHES |o--o{ ML_PREDICTIONS : "risk score"
    SENSORS |o--o{ ML_PREDICTIONS : "anomaly score"

    ORGANIZATIONS {
        int org_id PK
        text org_kind "manufacturer | carrier"
        text name UK
        text license_no UK
        text country
    }
    APP_USERS {
        int user_id PK
        text username UK
        text email UK
        text role_code "CHECK list"
        int org_id FK
    }
    TEMPERATURE_CLASSES {
        text class_code PK
        numeric min_temp_c
        numeric max_temp_c
    }
    PRODUCTS {
        int product_id PK
        int manufacturer_id FK
        text name
        text class_code FK
        numeric min_temp_c
        numeric max_temp_c
        int max_excursion_minutes
    }
    BATCHES {
        int batch_id PK
        text batch_code UK
        int product_id FK
        int parent_batch_id FK
        int quantity
        date expires_on
        text status
        timestamptz quarantined_at
        text quarantine_reason
        int quarantined_by FK
    }
    CUSTODIANS {
        int custodian_id PK
        text custodian_kind "facility | vehicle"
        text name UK
        text facility_type "facility only"
        text city "facility only"
        text registration_no UK "vehicle only"
        text vehicle_type "vehicle only"
        int org_id FK "plant owner / vehicle carrier"
    }
    SHIPMENTS {
        int shipment_id PK
        text shipment_code UK
        int carrier_id FK
        int origin_facility_id FK
        int destination_facility_id FK
        text status
    }
    SHIPMENT_BATCHES {
        int shipment_id PK,FK
        int batch_id PK,FK
    }
    SHIPMENT_LEGS {
        int leg_id PK
        int shipment_id FK
        smallint leg_no
        int from_facility_id FK
        int to_facility_id FK
        int vehicle_id FK
        timestamptz departed_at
        timestamptz arrived_at
    }
    CUSTODY_HANDOFFS {
        bigint handoff_id PK
        int batch_id FK
        int leg_id FK
        int from_custodian_id FK
        int to_custodian_id FK
        timestamptz handoff_at
        int recorded_by FK
        bool condition_ok
    }
    SENSORS {
        int sensor_id PK
        text serial_no UK
        int custodian_id FK
        text class_code FK
    }
    SENSOR_READINGS {
        int sensor_id PK,FK
        timestamptz read_at PK
        numeric temperature_c
        numeric humidity_pct
    }
    EXCURSIONS {
        bigint excursion_id PK
        int sensor_id FK
        timestamptz started_at
        timestamptz ended_at
        int duration_minutes "generated"
        text severity
    }
    LEDGER {
        bigint block_no PK
        char prev_hash UK
        char row_hash UK
        text event_type "HANDOFF, EXCURSION, QUARANTINE, ANCHOR ..."
        jsonb payload
        timestamptz created_at
    }
    ML_PREDICTIONS {
        bigint prediction_id PK
        text model_name
        text target_kind "batch | sensor_hour"
        int batch_id FK
        int sensor_id FK
        timestamptz hour_start
        real score
    }
```

`LEDGER` has no relationships on purpose: it is an immutable audit copy that must survive (and expose) changes
to the source tables, so it holds copies (JSONB payloads) rather than foreign keys.

## Design notes

* **15 tables.** Facts that can be derived are not stored as tables:
  * which batches an excursion affected -> view `v_excursion_batches` (interval overlap of excursion and custody period)
  * quarantine history -> `QUARANTINE` / `QUARANTINE_RELEASE` blocks in the ledger; `batches` keeps only the current state
  * Merkle-root anchors -> `ANCHOR` blocks in the ledger
  * user roles -> CHECK list on `app_users.role_code`
  * simulation ground truth and model metrics -> files (`python/out/`, `docs/ml_results.md`)
* **Single-table generalisation.** `custodians` holds both facilities and vehicles (discriminator
  `custodian_kind`), so custody always moves between two rows of one table. CHECK constraints force the
  facility-only columns to be NULL for vehicles and vice versa. `organizations` does the same for manufacturers
  and carriers; triggers check that each FK points at the right kind (e.g. `shipments.carrier_id` -> a carrier).
* **M:N relationship** shipments <-> batches is resolved by `shipment_batches`.
* **Recursive relationship** `batches.parent_batch_id` models lot splits (batch genealogy).
* **Weak-entity-like** `shipment_legs` is identified within its shipment by `UNIQUE (shipment_id, leg_no)`.
* `ml_predictions` uses two nullable FKs (`batch_id` or `sensor_id` + `hour_start`) chosen by `target_kind`,
  so every prediction still has a real foreign key.
