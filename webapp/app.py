#!/usr/bin/env python3
"""
Cold-Chain Tracker -- web front end (Component 8: forms, security and validation).

Run:   cd webapp && python app.py        then open http://localhost:5000
Login: admin_asha / insp_ravi / mfr_aurora / mfr_kestrel / trans_swiftcold / trans_frostline  (password demo123)

Security model (defence in depth):
  1. Authentication is done by PostgreSQL itself: the password is checked by opening a real connection
     as that role (SCRAM). The app never stores or compares passwords.
  2. Every request runs inside a transaction as  SET LOCAL ROLE <user>,  through the "authenticator"
     role cc_webapp (NOINHERIT, no privileges of its own) -> GRANTs and row-level security apply.
  3. The app also checks the role before showing a page (route guard), so users only see allowed forms.
  4. CSRF token on every POST, signed HttpOnly SameSite session cookie, 30-minute idle timeout,
     lock-out after 5 failed logins, CSP / X-Frame-Options / nosniff headers.
  5. All SQL is parameterised (no string concatenation) -> no SQL injection; Jinja auto-escaping -> no XSS.
Validation is done in three layers: HTML5 attributes (browser), Python validators (server),
and the database's own constraints and triggers (final authority; errors mapped to friendly messages).
"""
import datetime as dt
import functools
import os
import re
import secrets
import time

import psycopg2
import psycopg2.extras
import ai_copilot
from flask import Flask, abort, flash, g, jsonify, redirect, render_template, request, session, url_for

DB = dict(host=os.getenv("PGHOST", "localhost"), port=int(os.getenv("PGPORT", "5433")),
          dbname=os.getenv("PGDATABASE", "coldchain"))
AUTH_USER = os.getenv("CC_WEBAPP_USER", "cc_webapp")
AUTH_PASSWORD = os.getenv("CC_WEBAPP_PASSWORD", "webapp_dev_only")

app = Flask(__name__)
app.config.update(
    SECRET_KEY=os.getenv("FLASK_SECRET_KEY", secrets.token_hex(32)),
    SESSION_COOKIE_HTTPONLY=True,
    SESSION_COOKIE_SAMESITE="Lax",
    SESSION_COOKIE_SECURE=os.getenv("COOKIE_SECURE", "0") == "1",     # set 1 behind HTTPS
    PERMANENT_SESSION_LIFETIME=dt.timedelta(minutes=30),
)

ROLE_OF = {}                       # username -> application role (cached after login)
FAILED = {}                        # username -> [failures, locked_until]
MAX_FAILS, LOCK_SECONDS = 5, 300
USERNAME_RE = re.compile(r"^[a-z][a-z0-9_]{2,40}$")
BATCH_CODE_RE = re.compile(r"^[A-Z0-9-]{4,40}$")

SQLSTATE_MESSAGES = {
    "23505": "That value already exists (must be unique).",
    "23514": "The database rejected the values (a business rule or CHECK constraint failed).",
    "23503": "A referenced record does not exist.",
    "42501": "You are not permitted to perform this action on that record.",
    "02000": "Record not found or not visible to you.",
    "P0002": "Record not found or not visible to you.",
    "40001": "Another user changed this record at the same time. Please try again.",
    "40P01": "Another user changed this record at the same time. Please try again.",
}


# --------------------------------------------------------------------------- database access
def db_connect(user=None, password=None):
    conn = psycopg2.connect(**DB, user=user or AUTH_USER, password=password or AUTH_PASSWORD,
                            connect_timeout=5, application_name="coldchain-webapp")
    conn.autocommit = False
    return conn


def get_db():
    """One connection per request, already switched to the logged-in user's role."""
    if "db" not in g:
        g.db = db_connect()
        with g.db.cursor() as cur:
            cur.execute("SET search_path = coldchain, public")
            if session.get("user"):
                # Switch to the user's own database role (the server quotes the name; it was validated at
                # login). The connection lives only for this request, so the role cannot leak elsewhere.
                cur.execute("SELECT set_config('role', %s, false)", (session["user"],))
        g.db.commit()
    return g.db


@app.teardown_appcontext
def close_db(exc):
    conn = g.pop("db", None)
    if conn is not None:
        if exc is None:
            conn.commit()
        else:
            conn.rollback()
        conn.close()


def q(sql, params=(), one=False):
    with get_db().cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(sql, params)
        if cur.description is None:
            return None
        return cur.fetchone() if one else cur.fetchall()


def friendly_db_error(e):
    msg = SQLSTATE_MESSAGES.get(e.pgcode, "The database rejected the request.")
    detail = (e.diag.message_primary or "").strip()
    if e.pgcode in ("23514", "P0001", "02000") and detail:          # our own RAISE messages are user-readable
        msg = detail[0].upper() + detail[1:] + "."
    return msg


# --------------------------------------------------------------------------- security helpers
@app.before_request
def security_checks():
    session.permanent = True
    if session.get("user"):
        last = session.get("last_seen", 0)
        if time.time() - last > 1800:
            session.clear()
            flash("Session expired. Please log in again.", "warning")
            return redirect(url_for("login"))
        session["last_seen"] = time.time()
    if request.method == "POST":
        token = request.form.get("csrf_token", "")
        if not token or not secrets.compare_digest(token, session.get("csrf_token", "")):
            abort(400, "Invalid or missing CSRF token")


@app.after_request
def security_headers(resp):
    resp.headers["Content-Security-Policy"] = "default-src 'self'; style-src 'self'; form-action 'self'; frame-ancestors 'none'"
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["Referrer-Policy"] = "same-origin"
    resp.headers["Cache-Control"] = "no-store"
    return resp


@app.context_processor
def inject_globals():
    if "csrf_token" not in session:
        session["csrf_token"] = secrets.token_urlsafe(32)
    return {"csrf_token": session["csrf_token"], "me": session.get("user"), "my_role": session.get("role")}


def login_required(*roles):
    def deco(view):
        @functools.wraps(view)
        def wrapper(*a, **kw):
            if not session.get("user"):
                return redirect(url_for("login", next=request.path))
            if roles and session.get("role") not in roles:
                abort(403)
            return view(*a, **kw)
        return wrapper
    return deco


# --------------------------------------------------------------------------- validators (server side)
def v_required(form, field, label, errors, max_len=None):
    val = (form.get(field) or "").strip()
    if not val:
        errors[field] = f"{label} is required."
    elif max_len and len(val) > max_len:
        errors[field] = f"{label} must be at most {max_len} characters."
    return val


def v_int(form, field, label, errors, lo, hi):
    raw = (form.get(field) or "").strip()
    try:
        val = int(raw)
    except ValueError:
        errors[field] = f"{label} must be a whole number."
        return None
    if not lo <= val <= hi:
        errors[field] = f"{label} must be between {lo:,} and {hi:,}."
    return val


def v_date(form, field, label, errors):
    raw = (form.get(field) or "").strip()
    try:
        return dt.date.fromisoformat(raw)
    except ValueError:
        errors[field] = f"{label} must be a valid date (YYYY-MM-DD)."
        return None


def v_datetime(form, field, label, errors):
    raw = (form.get(field) or "").strip()
    try:
        return dt.datetime.fromisoformat(raw).replace(tzinfo=None)
    except ValueError:
        errors[field] = f"{label} must be a valid date and time."
        return None


def v_choice(form, field, label, errors, allowed):
    val = (form.get(field) or "").strip()
    if val not in allowed:
        errors[field] = f"Please choose a valid {label.lower()}."
        return None
    return val


# --------------------------------------------------------------------------- authentication
@app.route("/login", methods=["GET", "POST"])
def login():
    errors, username = {}, ""
    if request.method == "POST":
        username = (request.form.get("username") or "").strip().lower()
        password = request.form.get("password") or ""
        if not USERNAME_RE.match(username):
            errors["username"] = "Username: 3-41 characters, lowercase letters, digits and _ only."
        if not password:
            errors["password"] = "Password is required."
        fails, locked_until = FAILED.get(username, [0, 0])
        if not errors and locked_until > time.time():
            errors["form"] = f"Too many failed attempts. Try again in {int(locked_until - time.time()) // 60 + 1} min."
        if not errors:
            try:
                user_conn = db_connect(username, password)        # PostgreSQL verifies the password
            except psycopg2.OperationalError:
                fails += 1
                FAILED[username] = [fails, time.time() + LOCK_SECONDS if fails >= MAX_FAILS else 0]
                errors["form"] = "Invalid username or password."        # same message for both cases
            else:
                FAILED.pop(username, None)
                conn = user_conn                                  # look up the profile AS that user
                with conn.cursor() as cur:
                    cur.execute("""SELECT u.role_code, u.full_name, o.name FROM coldchain.app_users u
                                   LEFT JOIN coldchain.organizations o ON o.org_id = u.org_id
                                   WHERE u.username = %s AND u.is_active""", (username,))
                    row = cur.fetchone()
                conn.close()
                if not row:
                    errors["form"] = "This database login is not linked to an active application user."
                else:
                    session.clear()                                   # prevent session fixation
                    session.update(user=username, role=row[0], full_name=row[1], org=row[2],
                                   last_seen=time.time(), csrf_token=secrets.token_urlsafe(32))
                    flash(f"Welcome, {row[1]}.", "success")
                    nxt = request.args.get("next", "")
                    return redirect(nxt if nxt.startswith("/") and not nxt.startswith("//") else url_for("dashboard"))
    return render_template("login.html", errors=errors, username=username)


@app.route("/logout", methods=["POST"])
def logout():
    session.clear()
    flash("You have been logged out.", "success")
    return redirect(url_for("login"))


# --------------------------------------------------------------------------- dashboard
@app.route("/")
@login_required()
def dashboard():
    role = session["role"]
    data = {}
    if role in ("inspector", "admin"):
        data["kpi"] = q("""SELECT (SELECT count(*) FROM batches WHERE status IN ('active','in_transit','delivered')) AS circulating,
                                  (SELECT count(*) FROM v_at_risk_batches) AS at_risk,
                                  (SELECT count(*) FROM batches WHERE status = 'quarantined') AS quarantined,
                                  (SELECT is_valid FROM verify_ledger()) AS ledger_ok""", one=True)
        data["at_risk"] = q("""SELECT batch_code, product, status, excursion_minutes, allowance_minutes,
                                      exposure_ratio, risk_level, current_holder
                               FROM v_at_risk_batches LIMIT 10""")
        data["noncompliant"] = q("""SELECT facility, to_char(c.month, 'Mon YYYY') AS month_label, pct_in_range,
                                           excursions, compliance_status
                                    FROM mv_facility_compliance c WHERE compliance_status <> 'COMPLIANT'
                                    ORDER BY c.month DESC, pct_in_range LIMIT 8""")
    elif role == "transporter":
        data["shipments"] = q("""SELECT shipment_code, status, origin, destination, n_batches, n_legs,
                                        planned_departure, arrival_delay_h
                                 FROM v_shipment_overview WHERE status <> 'delivered'
                                 ORDER BY planned_departure LIMIT 15""")
        data["kpi"] = q("""SELECT count(*) FILTER (WHERE status = 'delivered') AS delivered,
                                  count(*) FILTER (WHERE status = 'in_transit') AS in_transit,
                                  count(*) FILTER (WHERE status = 'planned') AS planned
                           FROM shipments""", one=True)
    else:
        data["kpi"] = q("""SELECT count(*) AS total,
                                  count(*) FILTER (WHERE status IN ('active','in_transit','delivered')) AS circulating,
                                  count(*) FILTER (WHERE status = 'quarantined') AS quarantined
                           FROM batches""", one=True)
        data["batches"] = q("""SELECT batch_code, product, status, current_holder, expires_on
                               FROM v_batch_current_status ORDER BY batch_id DESC LIMIT 12""")
    return render_template("dashboard.html", data=data)


# --------------------------------------------------------------------------- form 1: register batch
@app.route("/batches/new", methods=["GET", "POST"])
@login_required("manufacturer", "admin")
def new_batch():
    products = q("""SELECT p.product_id, p.name, p.class_code, o.name AS manufacturer
                    FROM products p JOIN organizations o ON o.org_id = p.manufacturer_id
                    WHERE p.manufacturer_id = coalesce(app_manufacturer_id(), p.manufacturer_id)
                    ORDER BY o.name, p.name""")
    today = dt.date.today()
    form, errors = request.form, {}
    if request.method == "POST":
        code = v_required(form, "batch_code", "Batch code", errors, 40).upper()
        if code and "batch_code" not in errors and not BATCH_CODE_RE.match(code):
            errors["batch_code"] = "Batch code: 4-40 characters, A-Z, 0-9 and '-' only."
        pid = v_choice(form, "product_id", "Product", errors, {str(p["product_id"]) for p in products})
        qty = v_int(form, "quantity", "Quantity", errors, 1, 1_000_000)
        mfd = v_date(form, "manufactured_on", "Manufacture date", errors)
        exp = v_date(form, "expires_on", "Expiry date", errors)
        if mfd and mfd > today:
            errors["manufactured_on"] = "Manufacture date cannot be in the future."
        if mfd and exp and exp <= mfd:
            errors["expires_on"] = "Expiry date must be after the manufacture date."
        if mfd and exp and exp > mfd + dt.timedelta(days=5 * 365):
            errors["expires_on"] = "Shelf life over 5 years looks wrong; please check the expiry date."
        if not errors:
            try:
                plant = q("""SELECT c.custodian_id FROM custodians c JOIN products p ON p.manufacturer_id = c.org_id
                             WHERE p.product_id = %s AND c.facility_type = 'manufacturing_plant' LIMIT 1""",
                          (pid,), one=True)
                row = q("""INSERT INTO batches (batch_code, product_id, quantity, manufactured_on, expires_on)
                           VALUES (%s, %s, %s, %s, %s) RETURNING batch_id""", (code, pid, qty, mfd, exp), one=True)
                q("SELECT register_handoff(%s, NULL, %s, NULL, now(), true, 'released from production')",
                  (row["batch_id"], plant["custodian_id"]))
                get_db().commit()
                flash(f"Batch {code} registered and sealed in the ledger.", "success")
                return redirect(url_for("trace", code=code))
            except psycopg2.Error as e:
                get_db().rollback()
                if e.pgcode == "23505":
                    errors["batch_code"] = "This batch code already exists."
                else:
                    errors["form"] = friendly_db_error(e)
    return render_template("batch_form.html", products=products, form=form, errors=errors,
                           today=today.isoformat())


# --------------------------------------------------------------------------- form 2: plan a shipment
# Batches still at their manufacturer's plant, not expired and not already on an open shipment.
SHIPPABLE_SQL = """
SELECT b.batch_id, b.batch_code, b.quantity, p.name AS product, p.class_code,
       h.custodian_id AS holder_id, h.name AS holder
FROM batches b
JOIN products p   ON p.product_id = b.product_id
JOIN custodians h ON h.custodian_id = current_custodian(b.batch_id)
WHERE b.status = 'active' AND b.expires_on > current_date
  AND h.facility_type = 'manufacturing_plant' AND h.org_id = p.manufacturer_id
  AND NOT EXISTS (SELECT 1 FROM shipment_batches sb JOIN shipments s ON s.shipment_id = sb.shipment_id
                  WHERE sb.batch_id = b.batch_id AND s.status IN ('planned','in_transit'))
ORDER BY b.batch_id DESC"""


@app.route("/shipments/new", methods=["GET", "POST"])
@login_required("manufacturer", "admin")
def new_shipment():
    batches = {str(r["batch_id"]): r for r in q(SHIPPABLE_SQL)}
    destinations = q("""SELECT custodian_id, name, facility_type FROM custodians
                        WHERE facility_type IN ('hospital','clinic') ORDER BY facility_type DESC, name""")
    carriers = q("""SELECT o.org_id, o.name FROM organizations o
                    WHERE EXISTS (SELECT 1 FROM custodians c WHERE c.org_id = o.org_id AND c.custodian_kind = 'vehicle')
                    ORDER BY o.name""")
    now = dt.datetime.now().replace(second=0, microsecond=0)
    form, errors = request.form, {}
    if request.method == "POST":
        code = v_required(form, "shipment_code", "Shipment code", errors, 40).upper()
        if code and "shipment_code" not in errors and not BATCH_CODE_RE.match(code):
            errors["shipment_code"] = "Shipment code: 4-40 characters, A-Z, 0-9 and '-' only."
        bid = v_choice(form, "batch_id", "Batch", errors, set(batches))
        dest = v_choice(form, "destination_id", "Destination", errors, {str(r["custodian_id"]) for r in destinations})
        carrier = v_choice(form, "carrier_id", "Carrier", errors, {str(r["org_id"]) for r in carriers})
        dep = v_datetime(form, "planned_departure", "Planned departure", errors)
        arr = v_datetime(form, "planned_arrival", "Planned arrival", errors)
        if dep and arr and arr <= dep:
            errors["planned_arrival"] = "Planned arrival must be after the planned departure."
        if not errors:
            try:
                # Lock the batch, then re-check it: two users cannot plan the same batch at once.
                q("SELECT 1 FROM batches WHERE batch_id = %s FOR UPDATE", (bid,))
                batch = next((r for r in q(SHIPPABLE_SQL) if str(r["batch_id"]) == bid), None)
                vehicle = batch and q("""SELECT v.custodian_id, v.name FROM custodians v
                                         WHERE v.org_id = %s AND v.custodian_kind = 'vehicle'
                                           AND EXISTS (SELECT 1 FROM sensors s WHERE s.custodian_id = v.custodian_id
                                                       AND s.class_code = %s AND s.is_active)
                                         ORDER BY v.capacity_units >= %s DESC, v.custodian_id LIMIT 1""",
                                      (carrier, batch["class_code"], batch["quantity"]), one=True)
                storage = batch and q("""SELECT 1 AS ok FROM sensors WHERE custodian_id = %s AND class_code = %s
                                         AND is_active LIMIT 1""", (dest, batch["class_code"]), one=True)
                if not batch:
                    errors["batch_id"] = "This batch is no longer available to ship."
                elif not vehicle:
                    errors["carrier_id"] = f"This carrier has no {batch['class_code']} vehicle."
                elif not storage:
                    errors["destination_id"] = f"This facility has no {batch['class_code']} storage."
                if errors:
                    get_db().rollback()
                else:
                    ship = q("""INSERT INTO shipments (shipment_code, carrier_id, origin_facility_id,
                                       destination_facility_id, planned_departure, planned_arrival, created_by)
                                VALUES (%s, %s, %s, %s, %s::timestamp AT TIME ZONE 'Asia/Kolkata',
                                        %s::timestamp AT TIME ZONE 'Asia/Kolkata', app_user_id())
                                RETURNING shipment_id""",
                             (code, carrier, batch["holder_id"], dest, dep.isoformat(), arr.isoformat()), one=True)
                    q("INSERT INTO shipment_batches (shipment_id, batch_id) VALUES (%s, %s)", (ship["shipment_id"], bid))
                    q("""INSERT INTO shipment_legs (shipment_id, leg_no, from_facility_id, to_facility_id, vehicle_id)
                         VALUES (%s, 1, %s, %s, %s)""",
                      (ship["shipment_id"], batch["holder_id"], dest, vehicle["custodian_id"]))
                    get_db().commit()
                    carrier_name = next(r["name"] for r in carriers if str(r["org_id"]) == carrier)
                    flash(f"Shipment {code} created for batch {batch['batch_code']}. {carrier_name} "
                          f"({vehicle['name']}) can now record the handoffs.", "success")
                    return redirect(url_for("dashboard"))
            except psycopg2.Error as e:
                get_db().rollback()
                if e.pgcode == "23505":
                    errors["shipment_code"] = "This shipment code already exists."
                else:
                    errors["form"] = friendly_db_error(e)
    return render_template("shipment_form.html", batches=list(batches.values()), destinations=destinations,
                           carriers=carriers, form=form, errors=errors, departure=now.strftime("%Y-%m-%dT%H:%M"),
                           arrival=(now + dt.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M"))


# --------------------------------------------------------------------------- form 3: custody handoff
def sync_shipment(leg_id):
    """Bring leg times and shipment status in step with the recorded handoffs (same transaction)."""
    q("""UPDATE shipment_legs l SET departed_at = x.departed, arrived_at = x.arrived
         FROM (SELECT g.leg_id,
                      min(h.handoff_at) FILTER (WHERE h.to_custodian_id = g.vehicle_id) AS departed,
                      CASE WHEN count(DISTINCT h.batch_id) FILTER (WHERE h.to_custodian_id = g.to_facility_id)
                                = (SELECT count(*) FROM shipment_batches sb WHERE sb.shipment_id = g.shipment_id)
                           THEN max(h.handoff_at) FILTER (WHERE h.to_custodian_id = g.to_facility_id) END AS arrived
               FROM shipment_legs g JOIN custody_handoffs h ON h.leg_id = g.leg_id
               WHERE g.shipment_id = (SELECT shipment_id FROM shipment_legs WHERE leg_id = %s)
               GROUP BY g.leg_id) x
         WHERE l.leg_id = x.leg_id""", (leg_id,))
    q("""UPDATE shipments s
         SET status = CASE WHEN (SELECT bool_and(l.arrived_at IS NOT NULL) FROM shipment_legs l
                                 WHERE l.shipment_id = s.shipment_id) THEN 'delivered' ELSE 'in_transit' END
         WHERE s.shipment_id = (SELECT shipment_id FROM shipment_legs WHERE leg_id = %s)""", (leg_id,))


PENDING_SQL = """
WITH cur AS (
  SELECT DISTINCT ON (h.batch_id) h.batch_id, h.to_custodian_id AS holder
  FROM custody_handoffs h ORDER BY h.batch_id, h.handoff_at DESC, h.handoff_id DESC
)
SELECT b.batch_id, b.batch_code, p.name AS product, l.leg_id, s.shipment_code, l.leg_no,
       cur.holder AS from_id, custodian_name(cur.holder) AS from_name,
       CASE WHEN cur.holder = l.from_facility_id THEN l.vehicle_id ELSE l.to_facility_id END AS to_id,
       custodian_name(CASE WHEN cur.holder = l.from_facility_id THEN l.vehicle_id ELSE l.to_facility_id END) AS to_name,
       CASE WHEN cur.holder = l.from_facility_id THEN 'Load onto vehicle' ELSE 'Deliver to facility' END AS action
FROM shipment_legs l
JOIN shipments s        ON s.shipment_id = l.shipment_id
JOIN shipment_batches sb ON sb.shipment_id = s.shipment_id
JOIN batches b          ON b.batch_id = sb.batch_id AND b.status IN ('active','in_transit','delivered')
JOIN products p         ON p.product_id = b.product_id
JOIN cur                ON cur.batch_id = b.batch_id
WHERE (cur.holder = l.from_facility_id AND NOT EXISTS
         (SELECT 1 FROM custody_handoffs x WHERE x.batch_id = b.batch_id AND x.leg_id = l.leg_id))
   OR cur.holder = l.vehicle_id AND EXISTS
         (SELECT 1 FROM custody_handoffs x WHERE x.batch_id = b.batch_id AND x.leg_id = l.leg_id
                                            AND x.to_custodian_id = l.vehicle_id)
       AND NOT EXISTS          -- one vehicle can serve several legs: skip legs already completed
         (SELECT 1 FROM custody_handoffs x WHERE x.batch_id = b.batch_id AND x.leg_id = l.leg_id
                                            AND x.to_custodian_id = l.to_facility_id)
ORDER BY s.shipment_code, l.leg_no, b.batch_code
LIMIT 200"""


@app.route("/handoffs/new", methods=["GET", "POST"])
@login_required("transporter", "admin")
def new_handoff():
    pending = q(PENDING_SQL)
    options = {f"{r['batch_id']}:{r['leg_id']}:{r['from_id']}:{r['to_id']}": r for r in pending}
    form, errors = request.form, {}
    now = dt.datetime.now().replace(microsecond=0)          # keep seconds: quick successive handoffs stay in order
    if request.method == "POST":
        key = v_choice(form, "move", "Pending move", errors, set(options))
        cond = v_choice(form, "condition_ok", "Package condition", errors, {"yes", "no"})
        notes = (form.get("notes") or "").strip()
        if len(notes) > 300:
            errors["notes"] = "Notes must be at most 300 characters."
        if cond == "no" and len(notes) < 5:
            errors["notes"] = "Describe the problem (at least 5 characters) when the condition is not OK."
        when_raw = (form.get("handoff_at") or "").strip()
        try:
            when = dt.datetime.fromisoformat(when_raw)
            if when > now + dt.timedelta(minutes=5):
                errors["handoff_at"] = "Handoff time cannot be in the future."
            elif when < now - dt.timedelta(days=7):
                errors["handoff_at"] = "Handoffs older than 7 days must be entered by an administrator."
        except ValueError:
            errors["handoff_at"] = "Please enter a valid date and time."
        if not errors:
            m = options[key]
            try:
                # Simulated readings can put the last handoff ahead of the real clock: continue from there.
                last = q("""SELECT max(handoff_at) AT TIME ZONE 'Asia/Kolkata' AS at FROM custody_handoffs
                            WHERE batch_id = %s""", (m["batch_id"],), one=True)["at"]
                if last and last >= now and when <= last:
                    when = last + dt.timedelta(minutes=1)
                row = q("SELECT register_handoff(%s, %s, %s, %s, %s::timestamp AT TIME ZONE 'Asia/Kolkata', %s, %s) AS id",
                        (m["batch_id"], m["from_id"], m["to_id"], m["leg_id"], when.isoformat(),
                         cond == "yes", notes or None), one=True)
                sync_shipment(m["leg_id"])
                saved = q("SELECT handoff_at AT TIME ZONE 'Asia/Kolkata' AS at FROM custody_handoffs WHERE handoff_id = %s",
                          (row["id"],), one=True)["at"]
                get_db().commit()
                if saved > now + dt.timedelta(minutes=5):
                    flash(f"Time set to {saved:%d %b %H:%M} to follow the simulated sensor readings.", "warning")
                flash(f"Handoff {row['id']} recorded: {m['batch_code']} {m['from_name']} -> {m['to_name']} "
                      f"(sealed in ledger).", "success")
                return redirect(url_for("new_handoff"))
            except psycopg2.Error as e:
                get_db().rollback()
                errors["form"] = friendly_db_error(e)
    return render_template("handoff_form.html", pending=pending, form=form, errors=errors,
                           now=now.strftime("%Y-%m-%dT%H:%M:%S"))


# --------------------------------------------------------------------------- sensor simulator
# Batches held by the user's own organization (admins: all). simulate_readings() checks this again.
HELD_SQL = """
SELECT b.batch_id, b.batch_code, p.name AS product, c.name AS holder,
       tc.min_temp_c::float AS lo, tc.max_temp_c::float AS hi
FROM batches b
JOIN products p             ON p.product_id = b.product_id
JOIN temperature_classes tc ON tc.class_code = p.class_code
JOIN custodians c           ON c.custodian_id = current_custodian(b.batch_id)
WHERE b.status IN ('active','in_transit','delivered')
  AND (%s OR c.org_id = (SELECT org_id FROM app_users WHERE username = current_user))
ORDER BY b.batch_id DESC"""


def simulator_chart(state):
    """Pixel positions for the small temperature chart (drawn as SVG in the template)."""
    pts = state["readings"]
    if not pts:
        return None
    lo = min([state["lo"]] + [p["temp"] for p in pts])
    hi = max([state["hi"]] + [p["temp"] for p in pts])
    y = lambda t: round(150 - (t - lo) / (hi - lo) * 135, 1)
    step = 380 / max(len(pts) - 1, 1)
    return {"top": y(state["hi"]), "bottom": y(state["lo"]),
            "points": [dict(p, x=round(45 + i * step, 1), y=y(p["temp"])) for i, p in enumerate(pts)]}


@app.route("/simulator", methods=["GET", "POST"])
@login_required("manufacturer", "transporter", "admin")
def simulator():
    batches = q(HELD_SQL, (session["role"] == "admin",))
    form, errors, state = request.form, {}, None
    chosen = (request.values.get("batch_id") or "").strip()
    if request.method == "POST":
        bid = v_choice(form, "batch_id", "Batch", errors, {str(b["batch_id"]) for b in batches})
        n = v_int(form, "count", "Number of readings", errors, 1, 24)
        try:
            temp = round(float(form.get("temperature") or ""), 2)
            if not -100 <= temp <= 80:
                errors["temperature"] = "Temperature must be between -100 and 80 °C."
        except ValueError:
            errors["temperature"] = "Temperature must be a number."
        if not errors:
            try:
                hit = q("SELECT simulate_readings(%s, %s, %s) AS n", (bid, temp, n), one=True)["n"]
                get_db().commit()
                if hit > 1:
                    flash(f"{hit} batches were quarantined: every batch in the same storage went over its limit.", "warning")
                return redirect(url_for("simulator", batch_id=bid))
            except psycopg2.Error as e:
                get_db().rollback()
                errors["form"] = friendly_db_error(e)
    if re.fullmatch(r"[0-9]{1,9}", chosen):
        try:
            state = q("SELECT simulator_state(%s) AS s", (chosen,), one=True)["s"]
            state["code"] = q("SELECT batch_code FROM batches WHERE batch_id = %s", (chosen,), one=True)["batch_code"]
        except psycopg2.Error as e:
            get_db().rollback()
            state = None
            errors.setdefault("form", friendly_db_error(e))
    return render_template("simulator.html", batches=batches, form=form, errors=errors, chosen=chosen,
                           state=state, chart=state and simulator_chart(state))


# --------------------------------------------------------------------------- form 4: quarantine / release
@app.route("/quarantine", methods=["GET", "POST"])
@login_required("inspector", "admin")
def quarantine():
    circulating = q("""SELECT b.batch_id, b.batch_code, p.name AS product, b.status,
                              coalesce(r.risk_level, '-') AS risk
                       FROM batches b JOIN products p USING (product_id)
                       LEFT JOIN v_at_risk_batches r ON r.batch_id = b.batch_id
                       WHERE b.status IN ('active','in_transit','delivered')
                       ORDER BY (r.batch_id IS NULL), r.exposure_ratio DESC NULLS LAST, b.batch_code""")
    held = q("""SELECT b.batch_id, b.batch_code, p.name AS product, b.quarantined_at, b.quarantine_reason
                FROM batches b JOIN products p USING (product_id) WHERE b.status = 'quarantined'
                ORDER BY b.quarantined_at DESC""")
    form, errors = request.form, {}
    if request.method == "POST":
        action = v_choice(form, "action", "Action", errors, {"quarantine", "release"})
        if action == "quarantine":
            bid = v_choice(form, "batch_id", "Batch", errors, {str(r["batch_id"]) for r in circulating})
            reason = v_required(form, "reason", "Reason", errors, 300)
            if reason and len(reason) < 10 and "reason" not in errors:
                errors["reason"] = "Reason must be at least 10 characters."
            desc = form.get("descendants") == "on"
            if not errors:
                try:
                    n = q("SELECT quarantine_batch(%s, %s, NULL, %s) AS n", (bid, reason, desc), one=True)["n"]
                    get_db().commit()
                    flash(f"{n} batch(es) quarantined and sealed in the ledger.", "success")
                    return redirect(url_for("quarantine"))
                except psycopg2.Error as e:
                    get_db().rollback()
                    errors["form"] = friendly_db_error(e)
        elif action == "release":
            bid = v_choice(form, "release_batch_id", "Quarantined batch", errors, {str(r["batch_id"]) for r in held})
            note = v_required(form, "note", "Release note", errors, 300)
            if not errors:
                try:
                    q("SELECT release_quarantine(%s, %s)", (bid, note))
                    get_db().commit()
                    flash("Batch released from quarantine (event sealed in the ledger).", "success")
                    return redirect(url_for("quarantine"))
                except psycopg2.Error as e:
                    get_db().rollback()
                    errors["form"] = friendly_db_error(e)
    return render_template("quarantine_form.html", circulating=circulating, held=held, form=form, errors=errors)


# --------------------------------------------------------------------------- trace + ledger
@app.route("/trace")
@login_required()
def trace():
    code = (request.args.get("code") or "").strip().upper()
    batch, chain, error = None, [], None
    if code:
        if not BATCH_CODE_RE.match(code):
            error = "Batch code: 4-40 characters, A-Z, 0-9 and '-' only."
        else:
            batch = q("SELECT * FROM v_batch_current_status WHERE batch_code = %s", (code,), one=True)
            if batch is None:
                error = f"No batch {code} found (or you are not allowed to see it)."
            else:
                chain = q("""SELECT h.handoff_at, coalesce(custodian_name(h.from_custodian_id), 'PRODUCTION') AS from_name,
                                    custodian_name(h.to_custodian_id) AS to_name, h.condition_ok, h.notes,
                                    u.username AS recorded_by
                             FROM custody_handoffs h JOIN app_users u ON u.user_id = h.recorded_by
                             WHERE h.batch_id = %s ORDER BY h.handoff_at, h.handoff_id""", (batch["batch_id"],))
    return render_template("trace.html", code=code, batch=batch, chain=chain, error=error)


@app.route("/ledger")
@login_required("inspector", "admin")
def ledger():
    status = q("SELECT * FROM verify_ledger()", one=True)
    audit = q("SELECT * FROM audit_source_vs_ledger() LIMIT 10")
    feed = q("SELECT block_no, event_type, summary, hash_prefix, created_by, created_at FROM v_ledger_feed "
             "ORDER BY block_no DESC LIMIT 15")
    return render_template("ledger.html", status=status, audit=audit, feed=feed)


# --------------------------------------------------------------------------- live map
# One row per trip (shipment leg). Shipments, legs and cargo come from the row-level-secured tables,
# temperatures from v_my_trip_temps (sql/10_live_map.sql), so every user only gets their own trips.
TRIPS_SQL = """
SELECT l.leg_id AS id, s.shipment_code AS code, s.status, l.leg_no, o.name AS carrier, v.name AS truck,
       l.from_facility_id AS a, l.to_facility_id AS b,
       extract(epoch FROM l.departed_at)::bigint AS dep, extract(epoch FROM l.arrived_at)::bigint AS arr,
       extract(epoch FROM s.planned_arrival)::bigint AS plan,
       t.class_code AS cls, t.min_temp_c::float AS lo, t.max_temp_c::float AS hi,
       t.minutes, t.temps::float[] AS temps, t.excursions,
       (SELECT coalesce(json_agg(json_build_object('code', b.batch_code, 'product', p.name, 'qty', b.quantity)
                                 ORDER BY b.batch_code), '[]'::json)
        FROM shipment_batches sb JOIN batches b ON b.batch_id = sb.batch_id
        JOIN products p ON p.product_id = b.product_id WHERE sb.shipment_id = s.shipment_id) AS cargo
FROM shipment_legs l
JOIN shipments s       ON s.shipment_id = l.shipment_id
JOIN organizations o   ON o.org_id = s.carrier_id
JOIN custodians v      ON v.custodian_id = l.vehicle_id
JOIN v_my_trip_temps t ON t.leg_id = l.leg_id
WHERE l.departed_at IS NOT NULL
ORDER BY l.departed_at, l.leg_id"""


@app.route("/map")
@login_required()
def live_map():
    return render_template("map.html")


@app.route("/map/data")
@login_required()
def map_data():
    places = q("""SELECT custodian_id AS id, name, city, facility_type AS type, latitude::float AS lat, longitude::float AS lon
                  FROM custodians WHERE custodian_kind = 'facility' AND latitude IS NOT NULL AND longitude IS NOT NULL""")
    resp = jsonify(places=places, trips=q(TRIPS_SQL))
    resp.headers["Cache-Control"] = "no-store"
    return resp


# --------------------------------------------------------------------------- ask AI
AI_EXAMPLES = ["Which batches are at risk, and why?", "Which shipments are not delivered yet?",
               "Which batches had a problem reported at handoff?"]
AI_PER_MINUTE = 6
AI_CALLS = {}                      # username -> times of recent questions (limits cost)


def ai_connection():
    """Separate connection for AI-written SQL: the user's own role, READ ONLY, with a time limit."""
    conn = db_connect()
    conn.set_session(readonly=True)
    with conn.cursor() as cur:
        cur.execute("SET search_path = coldchain, public")
        cur.execute("SELECT set_config('statement_timeout', %s, false)", (str(ai_copilot.QUERY_TIMEOUT_MS),))
        cur.execute("SELECT set_config('role', %s, false)", (session["user"],))      # last: nobody can switch after this
    conn.commit()
    return conn


@app.route("/ask", methods=["GET", "POST"])
@login_required()
def ask_ai():
    question, error, result = "", None, None
    if request.method == "POST":
        question = (request.form.get("question") or "").strip()
        recent = [t for t in AI_CALLS.get(session["user"], []) if time.time() - t < 60]
        if not 5 <= len(question) <= 300:
            error = "Please ask a question of 5 to 300 characters."
        elif len(recent) >= AI_PER_MINUTE:
            error = "That's a lot of questions at once. Please wait a minute."
        else:
            AI_CALLS[session["user"]] = recent + [time.time()]
            conn = ai_connection()
            try:
                who = session["role"] + (f" at {session['org']}" if session.get("org") else "")
                result = ai_copilot.ask(conn, question, who)
            except ai_copilot.CopilotError as e:
                error = str(e)
            finally:
                conn.close()
    return render_template("ask.html", question=question, error=error, result=result, examples=AI_EXAMPLES,
                           configured=ai_copilot.is_configured())


@app.errorhandler(403)
def forbidden(e):
    return render_template("error.html", code=403, message="Your role is not allowed to open this page."), 403


@app.errorhandler(400)
def bad_request(e):
    return render_template("error.html", code=400, message=getattr(e, "description", "Bad request")), 400


@app.template_filter("ts")
def fmt_ts(v):
    if isinstance(v, dt.datetime):
        return v.astimezone(dt.timezone(dt.timedelta(hours=5, minutes=30))).strftime("%d %b %Y %H:%M")
    return v


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=int(os.getenv("PORT", "5000")), debug=False)
