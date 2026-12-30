#!/usr/bin/env python3
"""
generate_data.py -- reproducible synthetic data for the Cold-Chain Tracker.

What it builds (seeded, so every run gives identical data):
  * 8 manufacturers, 50 products, 30 facilities, 5 carriers, 40 vehicles, ~99 sensors
  * ~300 root batches + split children/grandchildren (~500 batches total)
  * shipments with 1-2 legs, every custody handoff written through register_handoff()
    (so the ledger is populated by the real triggers)
  * ~1.7 million 15-minute sensor readings (May-Oct 2026) with injected
    excursions, sensor glitches, slow drifts and outages (ground truth kept
    in python/out/ground_truth_anomalies.csv for evaluation -- not in the database)
  * runs flag_excursions() + auto-quarantine and refreshes the dashboards

Tampering scenarios (run AFTER a normal load, as superuser):
  python generate_data.py --tamper edit_payload      # change a sealed block's content
  python generate_data.py --tamper edit_and_rehash   # change content AND recompute its hash
  python generate_data.py --tamper delete_block      # delete a block
  python generate_data.py --tamper edit_source       # change custody_handoffs, ledger untouched
  python generate_data.py --tamper edit_payload --batch AUR-DEMO-001   # attack one chosen batch
  python generate_data.py --untamper                 # undo the last scenario
"""
import argparse
import csv
import io
import json
import math
import random
import sys
import time
from collections import defaultdict
from datetime import datetime, timedelta, timezone

import pathlib

import numpy as np

from db import connect

SEED = 42
OUT = pathlib.Path(__file__).resolve().parent / "out"
GROUND_TRUTH = OUT / "ground_truth_anomalies.csv"      # evaluation labels (kept outside the DB)
TAMPER_STATE = OUT / "tamper_state.json"               # backup for --untamper
UTC = timezone.utc
START = datetime(2026, 5, 1, tzinfo=UTC)
END = datetime(2026, 11, 1, tzinfo=UTC)          # readings cover [START, END)
INTERVAL_MIN = 15
N_ROOT_BATCHES = 330

CLASS_BAND = {"FRIDGE": (2.0, 8.0), "FREEZER": (-25.0, -15.0), "ULTRA": (-90.0, -60.0)}

# --------------------------------------------------------------------------
# Reference data (all names are fictional)
# --------------------------------------------------------------------------
MANUFACTURERS = [
    # key,      name,                      country, plant city, state, lat, lon,           {class: n_products}
    ("aurora",   "Aurora Biologics",        "India",   "Pune",          "Maharashtra",    18.52, 73.86, {"FRIDGE": 5, "ULTRA": 2}),
    ("kestrel",  "Kestrel Vaccines",        "India",   "Hyderabad",     "Telangana",      17.39, 78.49, {"FRIDGE": 3, "FREEZER": 3}),
    ("meridian", "Meridian Pharma",         "India",   "Ahmedabad",     "Gujarat",        23.02, 72.57, {"FRIDGE": 6}),
    ("nilgiri",  "Nilgiri Biotech",         "India",   "Bengaluru",     "Karnataka",      12.97, 77.59, {"FRIDGE": 3, "FREEZER": 3}),
    ("polaris",  "Polaris Life Sciences",   "Germany", "Chennai",       "Tamil Nadu",     13.08, 80.27, {"FRIDGE": 5, "ULTRA": 2}),
    ("sahyadri", "Sahyadri Immunologicals", "India",   "Baddi",         "Himachal Pradesh", 30.96, 76.79, {"FRIDGE": 6}),
    ("tundra",   "Tundra BioPharma",        "Finland", "Vadodara",      "Gujarat",        22.31, 73.18, {"FRIDGE": 2, "FREEZER": 4}),
    ("vega",     "Vega Therapeutics",       "USA",     "Visakhapatnam", "Andhra Pradesh", 17.69, 83.22, {"FRIDGE": 6}),
]

FRIDGE_PRODUCTS = [
    ("MMR", "vaccine"), ("Hepatitis B", "vaccine"), ("DTaP", "vaccine"), ("Rabies", "vaccine"),
    ("Typhoid Conjugate", "vaccine"), ("Rotavirus", "vaccine"), ("HPV", "vaccine"),
    ("Influenza Quadrivalent", "vaccine"), ("Pneumococcal PCV13", "vaccine"), ("Tetanus Toxoid", "vaccine"),
    ("Insulin Glargine", "insulin"), ("Insulin Aspart", "insulin"), ("Adalimumab", "biologic"),
    ("Trastuzumab", "biologic"), ("Hepatitis A", "vaccine"), ("Meningococcal ACWY", "vaccine"),
    ("Japanese Encephalitis", "vaccine"), ("Polio IPV", "vaccine"), ("BCG", "vaccine"),
    ("Amoxicillin Suspension", "antibiotic"),
]
FREEZER_PRODUCTS = [
    ("Varicella", "vaccine"), ("Zoster Live", "vaccine"), ("Oral Polio bOPV", "vaccine"),
    ("Yellow Fever", "vaccine"), ("Measles-Rubella", "vaccine"), ("Plasma Factor VIII", "biologic"),
]
ULTRA_PRODUCTS = [("mRNA COVID-19", "vaccine"), ("mRNA RSV", "vaccine")]
ALLOWANCE = {"FRIDGE": [60, 90, 120, 180, 240], "FREEZER": [120, 240, 360, 480], "ULTRA": [30, 60, 90, 120]}

WAREHOUSES = [("Bhiwandi Central Warehouse", "Bhiwandi", "Maharashtra", 19.30, 73.06),
              ("Gurugram Cold Store", "Gurugram", "Haryana", 28.46, 77.03),
              ("Kolkata Cold Store", "Kolkata", "West Bengal", 22.57, 88.36),
              ("Nagpur Hub Warehouse", "Nagpur", "Maharashtra", 21.15, 79.09)]
DCS = [("Lucknow Distribution Centre", "Lucknow", "Uttar Pradesh", 26.85, 80.95),
       ("Jaipur Distribution Centre", "Jaipur", "Rajasthan", 26.91, 75.79),
       ("Bhopal Distribution Centre", "Bhopal", "Madhya Pradesh", 23.26, 77.41),
       ("Coimbatore Distribution Centre", "Coimbatore", "Tamil Nadu", 11.02, 76.96)]
HOSPITALS = [("City General Hospital Patna", "Patna", "Bihar", 25.59, 85.14),
             ("Lakeview Hospital Bhubaneswar", "Bhubaneswar", "Odisha", 20.30, 85.82),
             ("Riverside Hospital Guwahati", "Guwahati", "Assam", 26.14, 91.74),
             ("Sunrise Hospital Kochi", "Kochi", "Kerala", 9.93, 76.27)]
CLINICS = [("PHC Nashik", "Nashik", "Maharashtra", 20.00, 73.79), ("PHC Indore", "Indore", "Madhya Pradesh", 22.72, 75.86),
           ("UPHC Kanpur", "Kanpur", "Uttar Pradesh", 26.45, 80.33), ("PHC Mysuru", "Mysuru", "Karnataka", 12.30, 76.64),
           ("PHC Surat", "Surat", "Gujarat", 21.17, 72.83), ("PHC Ranchi", "Ranchi", "Jharkhand", 23.34, 85.31),
           ("PHC Madurai", "Madurai", "Tamil Nadu", 9.93, 78.12), ("UPHC Varanasi", "Varanasi", "Uttar Pradesh", 25.32, 82.97),
           ("PHC Raipur", "Raipur", "Chhattisgarh", 21.25, 81.63), ("PHC Dehradun", "Dehradun", "Uttarakhand", 30.32, 78.03)]

CARRIERS = [("swiftcold", "SwiftCold Logistics", "MH"), ("frostline", "FrostLine Carriers", "DL"),
            ("polarpath", "PolarPath Transport", "KA"), ("chillchain", "ChillChain Express", "TN"),
            ("iceroute", "IceRoute Movers", "GJ")]
# per carrier: (vehicle_type, class, count)
FLEET = [("reefer_truck", "FRIDGE", 3), ("refrigerated_van", "FRIDGE", 2),
         ("reefer_truck", "FREEZER", 2), ("ultra_cold_truck", "ULTRA", 1)]

STAFF = [("admin_asha", "Asha Kulkarni", "admin"), ("system", "System Scheduler", "admin"),
         ("insp_ravi", "Ravi Menon", "inspector"), ("insp_meena", "Meena Iyer", "inspector"),
         ("insp_kiran", "Kiran Das", "inspector")]

CONDITION_NOTES = ["outer carton damp", "seal tape re-applied", "ice pack displaced", "lid latch loose"]


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def minute(dt):
    return dt.replace(second=0, microsecond=0)


# ==========================================================================
# Reference data
# ==========================================================================
def load_reference(cur, rng):
    ids = {"mfr": {}, "carrier": {}, "user": {}, "plant": {}, "products": [], "vehicles": defaultdict(list),
           "warehouses": [], "dcs": [], "hospitals": [], "clinics": [], "custodian_classes": {}}

    for key, name, country, *_ in MANUFACTURERS:
        cur.execute("INSERT INTO organizations (org_kind, name, license_no, country) "
                    "VALUES ('manufacturer',%s,%s,%s) RETURNING org_id",
                    (name, f"DL-{key.upper()}-{rng.randint(10000, 99999)}", country))
        ids["mfr"][key] = cur.fetchone()[0]

    for key, name, state_code in CARRIERS:
        cur.execute("INSERT INTO organizations (org_kind, name, license_no, country, phone) "
                    "VALUES ('carrier',%s,%s,'India',%s) RETURNING org_id",
                    (name, f"TR-{state_code}-{rng.randint(1000, 9999)}", f"+91 98{rng.randint(10000000, 99999999)}"))
        ids["carrier"][key] = cur.fetchone()[0]

    for username, full, role in STAFF:
        cur.execute("INSERT INTO app_users (username, full_name, email, role_code) VALUES (%s,%s,%s,%s) RETURNING user_id",
                    (username, full, f"{username}@coldchain.example", role))
        ids["user"][username] = cur.fetchone()[0]
    for key, name, *_ in MANUFACTURERS:
        cur.execute("""INSERT INTO app_users (username, full_name, email, role_code, org_id)
                       VALUES (%s,%s,%s,'manufacturer',%s) RETURNING user_id""",
                    (f"mfr_{key}", f"{name} QA Desk", f"qa@{key}.example", ids["mfr"][key]))
        ids["user"][f"mfr_{key}"] = cur.fetchone()[0]
    for key, name, _ in CARRIERS:
        cur.execute("""INSERT INTO app_users (username, full_name, email, role_code, org_id)
                       VALUES (%s,%s,%s,'transporter',%s) RETURNING user_id""",
                    (f"trans_{key}", f"{name} Dispatch", f"dispatch@{key}.example", ids["carrier"][key]))
        ids["user"][f"trans_{key}"] = cur.fetchone()[0]

    # products
    pools = {"FRIDGE": list(FRIDGE_PRODUCTS), "FREEZER": list(FREEZER_PRODUCTS), "ULTRA": list(ULTRA_PRODUCTS)}
    for key, name, _, city, state, lat, lon, mix in MANUFACTURERS:
        prefix = name.split()[0]
        for cls, n in mix.items():
            choices = rng.sample(pools[cls], n) if n <= len(pools[cls]) else pools[cls]
            lo, hi = CLASS_BAND[cls]
            for base, ptype in choices:
                cur.execute("""INSERT INTO products (manufacturer_id, name, product_type, class_code, min_temp_c,
                                                     max_temp_c, max_excursion_minutes, doses_per_unit)
                               VALUES (%s,%s,%s,%s,%s,%s,%s,%s) RETURNING product_id""",
                            (ids["mfr"][key], f"{prefix} {base}", ptype, cls, lo, hi,
                             rng.choice(ALLOWANCE[cls]), rng.choice([1, 1, 5, 10])))
                ids["products"].append({"id": cur.fetchone()[0], "mfr": key, "cls": cls})

    def facility(name, ftype, city, state, lat, lon, mfr_id=None):
        cur.execute("SELECT add_facility(%s,%s,%s,%s,%s,%s,%s)", (name, ftype, city, state, mfr_id, lat, lon))
        return cur.fetchone()[0]

    for key, name, _, city, state, lat, lon, mix in MANUFACTURERS:
        fid = facility(f"{name} Plant {city}", "manufacturing_plant", city, state, lat, lon, ids["mfr"][key])
        ids["plant"][key] = fid
        ids["custodian_classes"][fid] = list(mix.keys())
    for group, ftype, rows in (("warehouses", "warehouse", WAREHOUSES), ("dcs", "distribution_center", DCS),
                               ("hospitals", "hospital", HOSPITALS), ("clinics", "clinic", CLINICS)):
        for name, city, state, lat, lon in rows:
            fid = facility(name, ftype, city, state, lat, lon)
            ids[group].append(fid)
            ids["custodian_classes"][fid] = ["FRIDGE"] if ftype == "clinic" else ["FRIDGE", "FREEZER", "ULTRA"]

    letters = "ABCDEFGHJKLMNPRSTUVWXYZ"
    for key, name, state_code in CARRIERS:
        for vtype, cls, n in FLEET:
            for _ in range(n):
                reg = f"{state_code}{rng.randint(1, 49):02d}{rng.choice(letters)}{rng.choice(letters)}{rng.randint(1000, 9999)}"
                cap = {"reefer_truck": 4000, "refrigerated_van": 1200, "ultra_cold_truck": 800}[vtype]
                cur.execute("SELECT add_vehicle(%s,%s,%s,%s)", (ids["carrier"][key], reg, vtype, cap))
                vid = cur.fetchone()[0]
                ids["vehicles"][(key, cls, "van" if vtype == "refrigerated_van" else "truck")].append(vid)
                ids["custodian_classes"][vid] = [cls]

    # sensors: one per (custodian, storage class)
    models = {"FRIDGE": ["ThermoLog TL-200", "ColdSense CS-5"], "FREEZER": ["FrostTrack FT-9"], "ULTRA": ["CryoLog CL-1"]}
    ids["sensors"] = []
    n = 0
    for cust_id in sorted(ids["custodian_classes"]):
        for cls in ids["custodian_classes"][cust_id]:
            n += 1
            cur.execute("""INSERT INTO sensors (serial_no, custodian_id, class_code, model, reading_interval_min, installed_on)
                           VALUES (%s,%s,%s,%s,%s,%s) RETURNING sensor_id""",
                        (f"SN-{cls[:2]}-{n:05d}", cust_id, cls, rng.choice(models[cls]), INTERVAL_MIN,
                         (START - timedelta(days=rng.randint(30, 400))).date()))
            sensor_id = cur.fetchone()[0]
            cur.execute("SELECT custodian_kind FROM custodians WHERE custodian_id=%s", (cust_id,))
            ids["sensors"].append({"id": sensor_id, "custodian": cust_id, "cls": cls, "kind": cur.fetchone()[0]})
    return ids


# ==========================================================================
# Journey simulation -> time-ordered event list
# ==========================================================================
class Simulation:
    PRIO = {"create_batch": 0, "split": 1, "create_shipment": 2, "handoff": 3, "consume": 4}

    def __init__(self, rng, ids):
        self.rng, self.ids = rng, ids
        self.events = []
        self.seq = 0
        self.batches = {}          # sim batch id -> dict
        self.next_batch = 0
        self.next_ship = 0
        self.next_leg = 0
        self.code_seq = defaultdict(int)

    def ev(self, t, kind, **data):
        self.seq += 1
        self.events.append((t, self.PRIO[kind], self.seq, kind, data))

    def U(self, a, b):
        return self.rng.uniform(a, b)

    def hours(self, a, b):
        return timedelta(minutes=round(self.U(a, b) * 60))

    def new_batch(self, product, quantity, parent=None, mfd=None, exp=None, gen=0):
        self.next_batch += 1
        b = {"sid": self.next_batch, "product": product, "quantity": quantity, "parent": parent,
             "mfd": mfd, "exp": exp, "gen": gen, "cls": product["cls"]}
        self.batches[b["sid"]] = b
        return b

    def vehicle(self, carrier, cls, kind):
        if cls != "FRIDGE":
            kind = "truck"
        return self.rng.choice(self.ids["vehicles"][(carrier, cls, kind)])

    # ---------------------------------------------------------------------
    def run(self):
        ids, rng = self.ids, self.rng
        roots = []
        for _ in range(N_ROOT_BATCHES):
            p = rng.choice(ids["products"])
            t0 = minute(START + timedelta(days=self.U(1, 183)) + timedelta(hours=self.U(0, 10)))
            mfd = t0.date()
            shelf = rng.randint(25, 60) if rng.random() < 0.05 else rng.randint(180, 720)
            b = self.new_batch(p, rng.randrange(500, 5001, 100), mfd=mfd, exp=mfd + timedelta(days=shelf))
            mcode = p["mfr"][:3].upper()
            self.code_seq[mcode] += 1
            b["code"] = f"{mcode}-{p['id']:02d}-{t0:%y%m}-{self.code_seq[mcode]:04d}"
            b["ready"] = t0 + self.hours(6, 48)
            self.ev(t0, "create_batch", b=b["sid"], plant=ids["plant"][p["mfr"]],
                    user=ids["user"][f"mfr_{p['mfr']}"])
            roots.append(b)

        # Shipment A: plant -> warehouse, batches of the same plant+class within 24 h travel together
        groups = defaultdict(list)
        for b in roots:
            groups[(b["product"]["mfr"], b["cls"])].append(b)
        for (mfr, cls), lst in sorted(groups.items()):
            lst.sort(key=lambda x: x["ready"])
            cur_grp = []
            for b in lst + [None]:
                if b is not None and cur_grp and b["ready"] - cur_grp[0]["ready"] <= timedelta(hours=24) and len(cur_grp) < 4:
                    cur_grp.append(b)
                    continue
                if cur_grp:
                    self.ship_from_plant(mfr, cls, cur_grp)
                cur_grp = [b] if b is not None else []
        self.events.sort(key=lambda e: (e[0], e[1], e[2]))
        return self.events

    def ship_from_plant(self, mfr, cls, grp):
        ids = self.ids
        plant = ids["plant"][mfr]
        dep = minute(max(b["ready"] for b in grp) + self.hours(1, 6))
        if dep >= END + timedelta(days=5):
            return
        carrier = self.rng.choice(CARRIERS)[0]
        wh = self.rng.choice(ids["warehouses"])
        arr = minute(dep + self.hours(6, 36))
        legs = [(plant, wh, self.vehicle(carrier, cls, "truck"), dep, arr)]
        avail = max(b["ready"] for b in grp)
        arrived = self.plan_shipment(grp, carrier, plant, wh, legs, avail)
        if arrived:
            for i, b in enumerate(grp):
                self.at_warehouse(b, wh, arr + timedelta(minutes=i))

    def plan_shipment(self, units, carrier, origin, dest, legs, avail):
        """Creates shipment + legs + handoff events. Returns True if the final leg arrived before END."""
        self.next_ship += 1
        first_dep = legs[0][3]
        planned_dep = minute(first_dep - self.hours(0, 2))
        nominal = sum(((l[4] - l[3]) for l in legs), timedelta()) + timedelta(hours=2 * (len(legs) - 1))
        planned_arr = minute(planned_dep + nominal * self.U(0.85, 1.05))
        if planned_arr <= planned_dep:
            planned_arr = planned_dep + timedelta(hours=1)
        create_t = max(avail + timedelta(minutes=1), min(first_dep - timedelta(hours=12), END - timedelta(minutes=1)))
        leg_rows = []
        for no, (frm, to, veh, dep, arr) in enumerate(legs, start=1):
            self.next_leg += 1
            departed = dep < END and (no == 1 or leg_rows[-1]["arr"] is not None)
            arrived = departed and arr < END
            leg_rows.append({"lid": self.next_leg, "no": no, "from": frm, "to": to, "veh": veh,
                             "dep": dep if departed else None, "arr": arr if arrived else None})
        self.ev(create_t, "create_shipment", sid=self.next_ship, carrier=carrier, origin=origin, dest=dest,
                planned_dep=planned_dep, planned_arr=planned_arr, units=[u["sid"] for u in units], legs=leg_rows,
                code=f"SHP-{first_dep:%y%m}-{self.next_ship:05d}")
        user = self.ids["user"][f"trans_{carrier}"]
        for leg in leg_rows:
            for i, u in enumerate(units):
                if leg["dep"] is not None:
                    ok = self.rng.random() > 0.03
                    self.ev(leg["dep"] + timedelta(minutes=i), "handoff", b=u["sid"], frm=leg["from"], to=leg["veh"],
                            leg=leg["lid"], user=user, ok=ok, note=None if ok else self.rng.choice(CONDITION_NOTES))
                if leg["arr"] is not None:
                    ok = self.rng.random() > 0.03
                    self.ev(leg["arr"] + timedelta(minutes=i), "handoff", b=u["sid"], frm=leg["veh"], to=leg["to"],
                            leg=leg["lid"], user=user, ok=ok, note=None if ok else self.rng.choice(CONDITION_NOTES))
        return leg_rows[-1]["arr"] is not None

    def at_warehouse(self, b, wh, t_arr):
        dwell = self.hours(12, 192)
        if b["gen"] == 0 and self.rng.random() < 0.20:
            t_split = minute(t_arr + max(dwell / 2, timedelta(hours=2)))
            if t_split < END:
                children = self.split(b, t_split, self.rng.choice([2, 2, 3]))
                for c in children:
                    self.send_onward(c, wh, minute(t_split + self.hours(6, 96)), t_split)
                return
        self.send_onward(b, wh, minute(t_arr + dwell), t_arr)

    def split(self, b, t_split, k):
        usable = int(b["quantity"] * self.U(0.9, 1.0))
        cuts = sorted(self.rng.sample(range(1, usable), k - 1))
        parts = [hi - lo for lo, hi in zip([0] + cuts, cuts + [usable])]
        parts = [max(p, 1) for p in parts]
        children = []
        for i, q in enumerate(parts):
            c = self.new_batch(b["product"], q, parent=b["sid"], mfd=b["mfd"], exp=b["exp"], gen=b["gen"] + 1)
            c["code"] = f"{b['code']}-{chr(65 + i)}"
            children.append(c)
        self.ev(t_split, "split", parent=b["sid"], children=[c["sid"] for c in children], qty=parts,
                user=self.ids["user"]["system"])
        return children

    def send_onward(self, b, wh, t_ready, avail):
        ids = self.ids
        dep = minute(t_ready + self.hours(1, 4))
        if dep >= END + timedelta(days=5):
            return
        carrier = self.rng.choice(CARRIERS)[0]
        dc = self.rng.choice(ids["dcs"])
        arr1 = minute(dep + self.hours(5, 20))
        dep2 = minute(arr1 + self.hours(2, 20))
        arr2 = minute(dep2 + self.hours(1, 8))
        if b["cls"] == "FRIDGE":
            dest = self.rng.choice(ids["clinics"] * 2 + ids["hospitals"])
        else:
            dest = self.rng.choice(ids["hospitals"])
        legs = [(wh, dc, self.vehicle(carrier, b["cls"], "truck"), dep, arr1),
                (dc, dest, self.vehicle(carrier, b["cls"], "van"), dep2, arr2)]
        if self.plan_shipment([b], carrier, wh, dest, legs, avail):
            self.at_destination(b, dest, arr2)

    def at_destination(self, b, dest, t):
        ids = self.ids
        if dest in ids["hospitals"] and b["cls"] == "FRIDGE" and b["gen"] < 2 and self.rng.random() < 0.30:
            t_split = minute(t + self.hours(24, 72))
            if t_split < END:
                for c in self.split(b, t_split, 2):
                    dep = minute(t_split + self.hours(4, 48))
                    if dep >= END + timedelta(days=5):
                        continue
                    carrier = self.rng.choice(CARRIERS)[0]
                    clinic = self.rng.choice(ids["clinics"])
                    arr = minute(dep + self.hours(1, 6))
                    if self.plan_shipment([c], carrier, dest, clinic,
                                          [(dest, clinic, self.vehicle(carrier, "FRIDGE", "van"), dep, arr)], t_split):
                        self.consume_later(c, arr)
                return
        self.consume_later(b, t)

    def consume_later(self, b, t):
        tc = minute(t + self.hours(72, 960))
        if tc < END:
            self.ev(tc, "consume", b=b["sid"])


def execute_events(cur, sim, ids):
    db_batch, db_leg = {}, {}
    counts = defaultdict(int)
    for t, _, _, kind, d in sim.events:
        counts[kind] += 1
        if kind == "create_batch":
            b = sim.batches[d["b"]]
            cur.execute("""INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
                           VALUES (%s,%s,%s,%s,%s) RETURNING batch_id""",
                        (b["code"], b["product"]["id"], b["quantity"], b["mfd"], b["exp"]))
            db_batch[b["sid"]] = cur.fetchone()[0]
            cur.execute("SELECT register_handoff(%s, NULL, %s, NULL, %s, true, 'released from production', %s)",
                        (db_batch[b["sid"]], d["plant"], t, d["user"]))
        elif kind == "split":
            cur.execute("SELECT split_batch(%s, %s, %s, %s)", (db_batch[d["parent"]], d["qty"], t, d["user"]))
            for sid, bid in zip(d["children"], cur.fetchone()[0]):
                db_batch[sid] = bid
        elif kind == "create_shipment":
            cur.execute("""INSERT INTO shipments (shipment_code, carrier_id, origin_facility_id, destination_facility_id,
                                                  planned_departure, planned_arrival, status, created_by)
                           VALUES (%s,%s,%s,%s,%s,%s,'planned',%s) RETURNING shipment_id""",
                        (d["code"], ids["carrier"][d["carrier"]], d["origin"], d["dest"], d["planned_dep"],
                         d["planned_arr"], ids["user"]["system"]))
            ship_id = cur.fetchone()[0]
            for u in d["units"]:
                cur.execute("INSERT INTO shipment_batches (shipment_id, batch_id) VALUES (%s,%s)", (ship_id, db_batch[u]))
            for leg in d["legs"]:
                cur.execute("""INSERT INTO shipment_legs (shipment_id, leg_no, from_facility_id, to_facility_id,
                                                          vehicle_id, departed_at, arrived_at)
                               VALUES (%s,%s,%s,%s,%s,%s,%s) RETURNING leg_id""",
                            (ship_id, leg["no"], leg["from"], leg["to"], leg["veh"], leg["dep"], leg["arr"]))
                db_leg[leg["lid"]] = cur.fetchone()[0]
        elif kind == "handoff":
            cur.execute("SELECT register_handoff(%s,%s,%s,%s,%s,%s,%s,%s)",
                        (db_batch[d["b"]], d["frm"], d["to"], db_leg[d["leg"]], t, d["ok"], d["note"], d["user"]))
        elif kind == "consume":
            cur.execute("UPDATE batches SET status='consumed', closed_at=%s WHERE batch_id=%s AND status='delivered'",
                        (t, db_batch[d["b"]]))
    cur.execute("""
        UPDATE shipments s SET status = x.st
        FROM (SELECT shipment_id,
                     CASE WHEN bool_and(arrived_at IS NOT NULL) THEN 'delivered'
                          WHEN bool_or(departed_at IS NOT NULL) THEN 'in_transit'
                          ELSE 'planned' END AS st
              FROM shipment_legs GROUP BY shipment_id) x
        WHERE x.shipment_id = s.shipment_id""")
    return counts


# ==========================================================================
# Sensor readings with injected anomalies
# ==========================================================================
def generate_readings(conn, ids, nrng):
    n = int((END - START) / timedelta(minutes=INTERVAL_MIN))
    times = [START + timedelta(minutes=INTERVAL_MIN * i) for i in range(n)]
    tstr = [t.strftime("%Y-%m-%d %H:%M:%S+00") for t in times]
    hour_of_day = np.array([t.hour + t.minute / 60 for t in times])
    truth = []
    total = 0
    cur = conn.cursor()
    for s in ids["sensors"]:
        lo, hi = CLASS_BAND[s["cls"]]
        mid, half = (lo + hi) / 2, (hi - lo) / 2
        vehicle = s["kind"] == "vehicle"
        scale = half / 3.0
        # AR(1) noise + daily cycle + per-sensor offset
        sigma = (0.08 if not vehicle else 0.13) * scale
        eps = nrng.normal(0, sigma, n)
        ar = np.empty(n)
        ar[0] = 0
        for i in range(1, n):
            ar[i] = 0.9 * ar[i - 1] + eps[i]
        amp = (0.25 if not vehicle else 0.45) * scale
        temp = mid + nrng.uniform(-0.25, 0.25) * scale + amp * np.sin(2 * np.pi * (hour_of_day - 9) / 24) + ar
        if not vehicle:                       # door openings: small single-reading bumps, stay in range
            bumps = nrng.random(n) < 0.02
            temp[bumps] += nrng.uniform(0.2, 0.6, bumps.sum()) * scale
        temp = np.clip(temp, lo + 0.05 * half, hi - 0.05 * half)
        used = np.zeros(n, dtype=bool)
        keep = np.ones(n, dtype=bool)

        def free_window(length):
            for _ in range(50):
                st = int(nrng.integers(4, n - length - 4))
                if not used[st - 4: st + length + 4].any():
                    used[st - 4: st + length + 4] = True
                    return st
            return None

        # (1) true thermal excursions
        for _ in range(nrng.poisson(3.0 if vehicle else 1.5)):
            k = int(nrng.integers(2, 25)) if nrng.random() > 0.08 else int(nrng.integers(25, 97))
            st = free_window(k + 4)
            if st is None:
                continue
            st += 2
            low_side = s["cls"] == "FRIDGE" and nrng.random() < 0.25
            peak = nrng.uniform(0.3, 3.0) * half
            shape = np.sin(np.pi * (np.arange(k) + 0.5) / k)
            if low_side:
                temp[st:st + k] = lo - 0.05 - peak * shape - np.abs(nrng.normal(0, 0.02 * half, k))
                temp[st - 2:st] = lo + 0.15 * half
                temp[st + k:st + k + 2] = lo + 0.15 * half
            else:
                temp[st:st + k] = hi + 0.05 + peak * shape + np.abs(nrng.normal(0, 0.02 * half, k))
                temp[st - 2:st] = hi - 0.15 * half
                temp[st + k:st + k + 2] = hi - 0.15 * half
            truth.append((s["id"], "excursion", times[st], times[st] + timedelta(minutes=INTERVAL_MIN * k),
                          round(float(temp[st:st + k].min() if low_side else temp[st:st + k].max()), 2)))
        # (2) single-reading sensor glitches (not real excursions)
        for _ in range(nrng.poisson(1.5)):
            st = free_window(1)
            if st is None:
                continue
            temp[st] = mid + nrng.choice([-1, 1]) * nrng.uniform(4, 12) * half
            truth.append((s["id"], "sensor_glitch", times[st], times[st] + timedelta(minutes=INTERVAL_MIN),
                          round(float(np.clip(temp[st], -100, 80)), 2)))
        # (3) slow drift (failing compressor / miscalibration), then maintenance reset
        if nrng.random() < 0.15:
            k = int(nrng.integers(48, 193))
            st = free_window(k)
            if st is not None:
                rise = nrng.uniform(0.8, 1.6) * half
                temp[st:st + k] += np.linspace(0, rise, k)
                truth.append((s["id"], "drift", times[st], times[st] + timedelta(minutes=INTERVAL_MIN * k),
                              round(float(temp[st:st + k].max()), 2)))
        # (4) outages: no readings at all
        for _ in range(nrng.poisson(0.8)):
            k = int(nrng.integers(8, 97))
            st = free_window(k)
            if st is None:
                continue
            keep[st:st + k] = False
            truth.append((s["id"], "outage", times[st], times[st] + timedelta(minutes=INTERVAL_MIN * k), None))

        temp = np.clip(np.round(temp, 2), -99.9, 79.9)
        hum_base = {"FRIDGE": 50, "FREEZER": 30, "ULTRA": 15}[s["cls"]]
        hum = np.clip(np.round(hum_base + nrng.normal(0, 4, n), 2), 1, 99)
        cycle = int(nrng.integers(n // 3, n))
        phase = int(nrng.integers(0, cycle))
        battery = (100 - ((np.arange(n) + phase) % cycle) / cycle * 75).astype(int)

        buf = io.StringIO()
        sid = s["id"]
        for i in np.nonzero(keep)[0]:
            buf.write(f"{sid}\t{tstr[i]}\t{temp[i]:.2f}\t{hum[i]:.2f}\t{battery[i]}\n")
        buf.seek(0)
        cur.copy_expert("COPY sensor_readings (sensor_id, read_at, temperature_c, humidity_pct, battery_pct) "
                        "FROM STDIN", buf)
        total += int(keep.sum())
    OUT.mkdir(exist_ok=True)
    with open(GROUND_TRUTH, "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["sensor_id", "kind", "started_at", "ended_at", "peak_temp_c"])
        for sid, kind, st, en, peak in truth:
            w.writerow([sid, kind, st.isoformat(), en.isoformat(), "" if peak is None else peak])
    conn.commit()
    return total, len(truth)


# ==========================================================================
# Tampering scenarios
# ==========================================================================
def _load_state():
    if TAMPER_STATE.exists():
        return json.loads(TAMPER_STATE.read_text(encoding="utf-8"))
    return None


def tamper(conn, scenario, batch_code=None):
    """Apply one tamper scenario; the original rows are saved to out/tamper_state.json for --untamper."""
    if _load_state():
        sys.exit("A tamper scenario is still active -- run --untamper first.")
    cur = conn.cursor()
    cur.execute("SELECT max(block_no) FROM ledger WHERE event_type = 'CUSTODY_HANDOFF'")
    max_block = cur.fetchone()[0]
    if not max_block:
        sys.exit("Ledger has no handoff blocks; load data first.")
    cur.execute("""SELECT block_no FROM ledger WHERE event_type='CUSTODY_HANDOFF' AND block_no >= %s
                   ORDER BY block_no LIMIT 1""", (max_block // 3,))
    target = cur.fetchone()[0]
    if batch_code:                                    # aim at one batch: prefer a handoff reported as damaged
        cur.execute("""SELECT l.block_no FROM ledger l
                       JOIN custody_handoffs h ON h.handoff_id = l.entity_id
                       JOIN batches b ON b.batch_id = h.batch_id
                       WHERE l.event_type = 'CUSTODY_HANDOFF' AND b.batch_code = %s
                       ORDER BY h.condition_ok, l.block_no DESC LIMIT 1""", (batch_code.upper(),))
        row = cur.fetchone()
        if not row:
            sys.exit(f"No sealed handoff found for batch {batch_code}.")
        target = row[0]
    cur.execute("SELECT row_to_json(l)::jsonb FROM ledger l WHERE block_no=%s", (target,))
    ledger_row = cur.fetchone()[0]
    handoff_id = ledger_row["entity_id"]
    cur.execute("SELECT row_to_json(h)::jsonb FROM custody_handoffs h WHERE handoff_id=%s", (handoff_id,))
    handoff_row = cur.fetchone()[0]

    if scenario in ("edit_payload", "edit_and_rehash"):
        cur.execute("ALTER TABLE ledger DISABLE TRIGGER ledger_no_update")
        cur.execute("""UPDATE ledger SET payload = jsonb_set(payload, '{condition_ok}', 'true')
                                           || jsonb_build_object('notes', 'all good')
                       WHERE block_no = %s""", (target,))
        if scenario == "edit_and_rehash":
            cur.execute("""UPDATE ledger SET row_hash = ledger_compute_hash(prev_hash, block_no, event_type,
                                                       entity_table, entity_id, payload, created_at, created_by)
                           WHERE block_no = %s""", (target,))
        cur.execute("ALTER TABLE ledger ENABLE TRIGGER ledger_no_update")
    elif scenario == "delete_block":
        cur.execute("ALTER TABLE ledger DISABLE TRIGGER ledger_no_delete")
        cur.execute("DELETE FROM ledger WHERE block_no = %s", (target,))
        cur.execute("ALTER TABLE ledger ENABLE TRIGGER ledger_no_delete")
    elif scenario == "edit_source":
        cur.execute("ALTER TABLE custody_handoffs DISABLE TRIGGER handoffs_append_only")
        cur.execute("UPDATE custody_handoffs SET handoff_at = handoff_at - interval '3 hours' WHERE handoff_id = %s",
                    (handoff_id,))
        cur.execute("ALTER TABLE custody_handoffs ENABLE TRIGGER handoffs_append_only")
    conn.commit()
    OUT.mkdir(exist_ok=True)
    TAMPER_STATE.write_text(json.dumps({"scenario": scenario, "ledger_row": ledger_row,
                                        "handoff_row": handoff_row}), encoding="utf-8")
    log(f"Tamper scenario '{scenario}' applied to ledger block {target} (handoff {handoff_id}). "
        f"Now run: SELECT * FROM verify_ledger();  /  SELECT * FROM audit_source_vs_ledger();")


def untamper(conn):
    state = _load_state()
    if not state:
        sys.exit("Nothing to undo.")
    scenario, L, H = state["scenario"], state["ledger_row"], state["handoff_row"]
    cur = conn.cursor()
    if scenario in ("edit_payload", "edit_and_rehash"):
        cur.execute("ALTER TABLE ledger DISABLE TRIGGER ledger_no_update")
        cur.execute("UPDATE ledger SET payload=%s, row_hash=%s WHERE block_no=%s",
                    (json.dumps(L["payload"]), L["row_hash"], L["block_no"]))
        cur.execute("ALTER TABLE ledger ENABLE TRIGGER ledger_no_update")
    elif scenario == "delete_block":
        cur.execute("ALTER TABLE ledger DISABLE TRIGGER ledger_hash_chain")
        cur.execute("INSERT INTO ledger SELECT * FROM jsonb_populate_record(NULL::ledger, %s::jsonb)", (json.dumps(L),))
        cur.execute("ALTER TABLE ledger ENABLE TRIGGER ledger_hash_chain")
    elif scenario == "edit_source":
        cur.execute("ALTER TABLE custody_handoffs DISABLE TRIGGER handoffs_append_only")
        cur.execute("UPDATE custody_handoffs SET handoff_at=%s WHERE handoff_id=%s", (H["handoff_at"], H["handoff_id"]))
        cur.execute("ALTER TABLE custody_handoffs ENABLE TRIGGER handoffs_append_only")
    conn.commit()
    TAMPER_STATE.unlink()
    log(f"Scenario '{scenario}' undone.")


# ==========================================================================
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tamper", choices=["edit_payload", "edit_and_rehash", "delete_block", "edit_source"])
    ap.add_argument("--batch", help="with --tamper: attack this batch's handoff, e.g. AUR-DEMO-001")
    ap.add_argument("--untamper", action="store_true")
    ap.add_argument("--seed", type=int, default=SEED)
    args = ap.parse_args()

    conn = connect()
    if args.tamper:
        tamper(conn, args.tamper, args.batch)
        return
    if args.untamper:
        untamper(conn)
        return

    cur = conn.cursor()
    cur.execute("SELECT count(*) FROM organizations")
    if cur.fetchone()[0]:
        sys.exit("Database already contains data. Run `python run_all.py --schema` (fresh schema) first.")

    if TAMPER_STATE.exists():          # stale state from a previous database
        TAMPER_STATE.unlink()
    rng = random.Random(args.seed)
    nrng = np.random.default_rng(args.seed)
    t_start = time.time()

    log("Loading reference data ...")
    ids = load_reference(cur, rng)
    conn.commit()
    log(f"  {len(ids['products'])} products, {len(ids['custodian_classes'])} custodians, {len(ids['sensors'])} sensors")

    log("Simulating batch journeys ...")
    sim = Simulation(rng, ids)
    sim.run()
    log(f"  {len(sim.events)} events for {len(sim.batches)} batches")
    counts = execute_events(cur, sim, ids)
    conn.commit()
    log(f"  executed: {dict(counts)}")

    log("Generating sensor readings (this is the big one) ...")
    total, n_truth = generate_readings(conn, ids, nrng)
    log(f"  {total:,} readings, {n_truth} injected anomalies")

    conn.autocommit = True
    cur = conn.cursor()
    log("ANALYZE ...")
    cur.execute("ANALYZE")
    log("Running flag_excursions(auto_quarantine => true) ...")
    cur.execute("SELECT * FROM flag_excursions(p_auto_quarantine => true)")
    log(f"  new_excursions, batch_links, quarantined = {cur.fetchone()}")
    log("Refreshing materialized views ...")
    cur.execute("CALL refresh_dashboards()")
    cur.execute("SELECT * FROM verify_ledger()")
    log(f"  verify_ledger(): {cur.fetchone()[:4]}")
    cur.execute("""SELECT (SELECT count(*) FROM batches), (SELECT count(*) FROM shipments),
                          (SELECT count(*) FROM custody_handoffs), (SELECT count(*) FROM ledger),
                          (SELECT count(*) FROM excursions),
                          (SELECT count(*) FILTER (WHERE rule_spoiled) FROM v_rule_spoilage_label)""")
    b, s, h, l, e, sp = cur.fetchone()
    log(f"Done in {time.time() - t_start:.0f}s: {b} batches, {s} shipments, {h} handoffs, {l} ledger blocks, "
        f"{e} excursions, {sp} batches over allowance (rule label)")


if __name__ == "__main__":
    main()
