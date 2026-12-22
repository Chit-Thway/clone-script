# Universal smoke test. clone.sh runs it in a browser container after making or
# updating a copy. It checks the basics every WordPress site should pass, and
# prints one line per check:
#   OK    passed
#   WARN  worth a look, but doesn't count as broken
#   FAIL  the site is broken here
# Screenshots go to clones/<site>/checks. Exit code 10 if a check failed
# (any other non-zero code means the test itself crashed).
import os
import re
import sys

from playwright.sync_api import sync_playwright

SITE = os.environ["SITE_URL"]             # http://localhost:8100
USER = os.environ["WP_USER"]
PASSWORD = os.environ["WP_PASSWORD"]
SCREENSHOTS = "/checks"

# What WordPress or PHP prints on a page when something is broken
BROKEN = {
    "the WordPress critical error page": re.compile(r"There has been a critical error", re.I),
    "a PHP fatal error":                 re.compile(r"<b>Fatal error</b>:|PHP Fatal error:"),
    "a PHP parse error":                 re.compile(r"<b>Parse error</b>:"),
    "a database connection error":       re.compile(r"Error establishing a database connection", re.I),
}
PHP_WARNING = re.compile(r"<b>(Warning|Notice|Deprecated)</b>:")

failed = False


def report(level, text):
    global failed
    failed = failed or level == "FAIL"
    print(f"      {level:<5} {text}", flush=True)


def check_page(page, name, path, screenshot):
    """Opens one page and reports what's wrong with it. Returns True if it loaded."""
    js_errors = []
    def on_js_error(error):
        js_errors.append((str(error).splitlines() or ["(no message)"])[0])
    page.on("pageerror", on_js_error)
    try:
        response = page.goto(SITE + path, wait_until="load", timeout=60_000)
    except Exception as error:
        report("FAIL", f"{name} didn't load: {str(error).splitlines()[0]}")
        return False
    finally:
        page.remove_listener("pageerror", on_js_error)
    html = page.content()
    page.screenshot(path=f"{SCREENSHOTS}/{screenshot}")
    status = response.status if response else 0

    found = [label for label, pattern in BROKEN.items() if pattern.search(html)]
    if found:
        report("FAIL", f"{name} shows {', '.join(found)}")
    elif status != 200:
        report("FAIL", f"{name} returned status {status}")
    else:
        report("OK", f"{name} loads")
    warnings = len(PHP_WARNING.findall(html))
    if warnings:
        report("WARN", f"{name} shows {warnings} PHP warning(s) or notice(s)")
    if js_errors:
        report("WARN", f"{name} has {len(js_errors)} JavaScript error(s), first: {js_errors[0][:100]}")
    return not found and status == 200


def check_login(page):
    """Logs in to wp-admin as localadmin and checks the dashboard."""
    try:
        response = page.goto(SITE + "/wp-login.php", wait_until="load", timeout=60_000)
    except Exception as error:
        report("FAIL", f"The login page didn't load: {str(error).splitlines()[0]}")
        return
    if response is None or response.status == 404 or page.locator("#user_login").count() == 0:
        report("WARN", "The normal login page isn't there (a plugin may hide or replace it), so login wasn't tested")
        return
    page.fill("#user_login", USER)
    page.fill("#user_pass", PASSWORD)
    page.click("#wp-submit")
    page.wait_for_load_state("load")
    if page.locator("#login_error").count():
        report("FAIL", "Logging in to wp-admin failed: " + page.locator("#login_error").inner_text().strip()[:100])
    elif "/wp-admin" not in page.url:
        report("WARN", f"Login didn't reach the dashboard (ended at {page.url}); maybe a two-factor or login plugin")
    else:
        report("OK", "Logging in to wp-admin works")
        check_page(page, "The dashboard", "/wp-admin/", "dashboard.png")


with sync_playwright() as playwright:
    browser = playwright.chromium.launch()
    page = browser.new_page(viewport={"width": 1280, "height": 800})
    check_page(page, "The home page", "/", "home.png")
    check_login(page)
    browser.close()

sys.exit(10 if failed else 0)
