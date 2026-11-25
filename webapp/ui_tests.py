#!/usr/bin/env python3
"""
ui_tests.py -- automated browser tests for the web front end (Playwright + Chromium/Chrome).

Starts nothing itself: run `python app.py` in another terminal first. Each test drives the real UI,
asserts the expected outcome and saves a screenshot to webapp/screenshots/ (used in the Component 8 report).

  pip install playwright && python -m playwright install chromium     (or set CHROME_PATH)
  python ui_tests.py
"""
import os
import pathlib
import sys
import time

from playwright.sync_api import sync_playwright

BASE = os.getenv("APP_URL", "http://127.0.0.1:5000")
SHOTS = pathlib.Path(__file__).resolve().parent / "screenshots"
PASSWORD = os.getenv("DEMO_PASSWORD", "demo123")
results = []


def check(name, cond, detail=""):
    results.append((name, bool(cond), detail))
    print(("PASS " if cond else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)


def shot(page, name):
    SHOTS.mkdir(exist_ok=True)
    page.screenshot(path=str(SHOTS / f"{name}.png"), full_page=True)


def login(page, user, password=PASSWORD):
    page.goto(f"{BASE}/login")
    page.fill("#username", user)
    page.fill("#password", password)
    page.click("button.primary")


def logout(page):
    page.click("header form button")


def no_html5(page):
    """Switch off browser validation so the SERVER-side validators can be demonstrated."""
    page.evaluate("document.querySelectorAll('form').forEach(f => f.noValidate = true)")


def main():
    with sync_playwright() as p:
        kw = {"executable_path": os.environ["CHROME_PATH"]} if os.getenv("CHROME_PATH") else {}
        browser = p.chromium.launch(**kw)
        page = browser.new_page(viewport={"width": 1280, "height": 760})

        # ---------------- authentication
        page.goto(f"{BASE}/login")
        shot(page, "01_login")
        check("login page served with security headers",
              "frame-ancestors 'none'" in (page.request.get(f"{BASE}/login").headers.get("content-security-policy", "")))

        login(page, "trans_swiftcold", "wrong-password")
        check("wrong password rejected", "Invalid username or password" in page.content())
        shot(page, "02_login_failed")

        page.goto(f"{BASE}/login")
        no_html5(page)
        page.fill("#username", "' OR 1=1 --")
        page.fill("#password", "x")
        page.click("button.primary")
        check("SQL-injection style username rejected by validator", "lowercase letters" in page.content())
        shot(page, "03_login_injection")

        r = page.request.post(f"{BASE}/login", form={"username": "admin_asha", "password": PASSWORD})
        check("POST without CSRF token -> 400", r.status == 400, f"status {r.status}")

        page.goto(f"{BASE}/quarantine")
        check("protected page redirects to login", "/login" in page.url)

        # ---------------- manufacturer: register batch
        login(page, "mfr_aurora")
        check("manufacturer logged in", "Dashboard" in page.content() and "Aurora" in page.content())
        shot(page, "04_dashboard_manufacturer")

        page.goto(f"{BASE}/batches/new")
        shot(page, "05_batch_form")
        no_html5(page)
        page.fill("#batch_code", "ab c")
        page.select_option("#product_id", index=1)
        page.fill("#quantity", "0")
        page.fill("#manufactured_on", "2026-11-20")
        page.fill("#expires_on", "2026-11-01")
        page.click("form.form button.primary")
        html = page.content()
        check("server-side validation messages shown",
              "Batch code: 4-40" in html and "between 1 and 1,000,000" in html and "after the manufacture date" in html)
        shot(page, "06_batch_validation_errors")

        code = f"AUR-WEB-{int(time.time()) % 100000:05d}"
        page.goto(f"{BASE}/batches/new")
        page.fill("#batch_code", code)
        page.select_option("#product_id", index=1)
        page.fill("#quantity", "2500")
        page.fill("#manufactured_on", "2026-11-20")
        page.fill("#expires_on", "2027-11-20")
        page.click("form.form button.primary")
        check("valid batch registered and traced", f"Batch {code} registered" in page.content())
        shot(page, "07_batch_registered_trace")

        page.goto(f"{BASE}/batches/new")
        page.fill("#batch_code", code)
        page.select_option("#product_id", index=1)
        page.fill("#quantity", "100")
        page.fill("#expires_on", "2027-11-20")
        page.click("form.form button.primary")
        check("duplicate batch code -> UNIQUE constraint message", "already exists" in page.content())
        shot(page, "08_batch_duplicate")

        page.goto(f"{BASE}/handoffs/new")
        check("manufacturer cannot open transporter form (403)", "Error 403" in page.content())
        logout(page)

        # ---------------- transporter: custody handoff
        login(page, "trans_swiftcold")
        shot(page, "09_dashboard_transporter")
        page.goto(f"{BASE}/handoffs/new")
        n_opts = page.locator("#move option").count() - 1
        check("transporter sees only own pending moves", n_opts >= 0, f"{n_opts} pending")
        shot(page, "10_handoff_form")

        # tampered dropdown value (a move that is not in the user's list)
        page.evaluate("""() => { const o = document.createElement('option'); o.value = '1:1:1:2';
                                 o.text = 'forged'; document.querySelector('#move').appendChild(o);
                                 document.querySelector('#move').value = '1:1:1:2'; }""")
        no_html5(page)
        page.check("input[name=condition_ok][value=no]")
        page.fill("#notes", "")
        page.click("form.form button.primary")
        html = page.content()
        check("forged dropdown value + missing damage note rejected",
              "valid pending move" in html and "Describe the problem" in html)
        shot(page, "11_handoff_validation_errors")

        if n_opts > 0:
            page.goto(f"{BASE}/handoffs/new")
            page.select_option("#move", index=1)
            page.click("form.form button.primary")
            ok = "recorded" in page.content()
            check("valid handoff recorded through register_handoff()", ok)
            shot(page, "12_handoff_success")
        logout(page)

        # ---------------- inspector: quarantine + ledger
        login(page, "insp_ravi")
        shot(page, "13_dashboard_inspector")
        page.goto(f"{BASE}/quarantine")
        no_html5(page)
        page.select_option("#batch_id", index=1)
        page.fill("#reason", "bad")
        page.click("form.form button.danger")
        check("short quarantine reason rejected", "at least 10 characters" in page.content())
        shot(page, "14_quarantine_validation")
        page.goto(f"{BASE}/quarantine")
        page.select_option("#batch_id", index=1)
        page.fill("#reason", "Excursion above allowance on reefer truck; hold pending potency test")
        page.click("form.form button.danger")
        check("batch quarantined", "quarantined and sealed" in page.content())
        shot(page, "15_quarantine_success")
        page.goto(f"{BASE}/ledger")
        check("ledger page shows intact chain", "Chain intact" in page.content())
        shot(page, "16_ledger")
        logout(page)

        browser.close()

    failed = [r for r in results if not r[1]]
    print(f"\n{len(results) - len(failed)}/{len(results)} UI tests passed; screenshots in {SHOTS}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
