#!/usr/bin/env python3
"""UI-/PWA-Check für die live laufende Wxnderlist-Instanz (Playwright Chromium).

Aufruf:
  python3 harness/ui_check.py --base-url http://10.120.1.12:4000 \
      --email admin@example.com --password '<passwort>' \
      --out-dir docs --json /tmp/wx-ui-check.json
  # oder klassisch per Einmal-Link:
  python3 harness/ui_check.py --base-url http://10.120.1.12:4000 \
      --signin-link http://10.120.1.12:4000/sign_in/<token> \
      --out-dir docs --json /tmp/wx-ui-check.json

Macht: Sign-in per E-Mail+Passwort (oder Einmal-Link), Demo-Liste + To-dos
anlegen, Desktop- (768/1024/1280/1440/1920) und Mobile-Checks (320–430 px),
PWA-Bausteine, Screenshots (preview.png 1440×900, preview-mobile.png 390×844).
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.request
from urllib.parse import urljoin

from playwright.sync_api import sync_playwright

WIDTHS_MOBILE = [320, 360, 375, 390, 414, 430]
WIDTHS_DESKTOP = [768, 1024, 1280, 1440, 1920]
DEMO_TODOS = ["Plan the week", "Buy groceries", "Call the team", "Book the trip"]


def http_get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "wx-ui-check"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            body = r.read()
            return r.status, r.headers.get("content-type", ""), body
    except Exception as e:  # noqa: BLE001
        return 0, "", str(e).encode()


def attach_console(page, errors, failed):
    page.on("console", lambda m: errors.append(m.text) if m.type == "error" else None)
    page.on(
        "requestfailed",
        lambda r: failed.append(f"{r.method} {r.url} {r.failure}"),
    )
    page.on(
        "response",
        lambda r: failed.append(f"{r.status} {r.url}") if r.status >= 400 else None,
    )


def check_layout(page, width, results, label):
    info = page.evaluate(
        """() => {
            const de = document.documentElement, b = document.body;
            const htmlStyle = getComputedStyle(de);
            const vw = window.innerWidth;
            const visible = (el) => el.checkVisibility({checkVisibilityCSS: true, visibilityProperty: true, opacityProperty: true});
            const bad = [];
            for (const el of document.querySelectorAll('body *')) {
                const r = el.getBoundingClientRect();
                if (r.width === 0 || r.height === 0 || !visible(el)) continue;
                if (r.right > vw + 0.5 || r.left < -0.5) {
                    // gewollte horizontale Scroller tolerieren
                    let p = el.parentElement, inScroller = false;
                    while (p) {
                        const st = getComputedStyle(p);
                        if ((st.overflowX === 'auto' || st.overflowX === 'scroll') && p.scrollWidth > p.clientWidth) { inScroller = true; break; }
                        p = p.parentElement;
                    }
                    if (!inScroller) bad.push({tag: el.tagName, cls: (el.className || '').toString().slice(0, 80),
                        right: Math.round(r.right * 10) / 10, left: Math.round(r.left * 10) / 10});
                }
            }
            const textTypes = new Set(['text','email','password','search','number','tel','url','date','time','datetime-local','month','week']);
            const inputs = [...document.querySelectorAll('input, select, textarea')].filter(el => {
                const r = el.getBoundingClientRect();
                if (!(r.width > 0 && r.height > 0) || !visible(el)) return false;
                if (el.tagName === 'INPUT' && !textTypes.has(el.type)) return false;
                return true;
            }).map(el => ({tag: el.tagName, type: el.type || '', fs: parseFloat(getComputedStyle(el).fontSize)}));
            const smallInputs = inputs.filter(i => i.fs < 16);
            const touchTargets = [...document.querySelectorAll('button, a, summary, [role=button]')].filter(el => {
                const r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0 && visible(el);
            }).map(el => ({text: (el.textContent || '').trim().slice(0, 30), w: Math.round(el.getBoundingClientRect().width), h: Math.round(el.getBoundingClientRect().height)}));
            const smallTargets = touchTargets.filter(t => t.w < 40 || t.h < 40).slice(0, 8);
            return {
                innerWidth: vw,
                scrollWidth: de.scrollWidth,
                bodyScrollWidth: b.scrollWidth,
                overflowX: htmlStyle.overflowX,
                overscrollBehaviorX: htmlStyle.overscrollBehaviorX,
                bad: bad.slice(0, 10),
                badCount: bad.length,
                smallInputs,
                smallTargets,
            };
        }"""
    )
    page.evaluate("window.scrollTo(200, 0)")
    scroll_x = page.evaluate("window.scrollX")
    ok = (
        info["scrollWidth"] <= info["innerWidth"] + 1
        and info["bodyScrollWidth"] <= info["innerWidth"] + 1
        and info["badCount"] == 0
    )
    results[label] = {
        "width": width,
        "ok": ok,
        "scrollX": scroll_x,
        **{k: info[k] for k in ("innerWidth", "scrollWidth", "bodyScrollWidth", "overflowX", "overscrollBehaviorX", "badCount", "bad", "smallInputs", "smallTargets")},
    }
    return ok


def finish_sign_in(page, base_url):
    # Optionaler Name-Schritt (/welcome) bei neuen Konten
    for _ in range(3):
        if "/welcome" in page.url or page.locator("#name-step").count() > 0:
            try:
                page.fill("#name-step input[name=name]", "Demo Admin")
            except Exception:  # noqa: BLE001
                pass
            try:
                page.click("#name-step button[type=submit]")
            except Exception:  # noqa: BLE001
                pass
            page.wait_for_load_state("domcontentloaded")
        else:
            break
    page.wait_for_url(re.compile(r"/app"), timeout=20000)
    page.wait_for_selector("#wx-app", timeout=20000)


def sign_in_password(page, base_url, email, password):
    page.goto(urljoin(base_url, "sign_in"), wait_until="domcontentloaded")
    page.wait_for_selector("input[name=email]", timeout=20000)
    if page.locator("input[name=password]").count() == 0:
        raise RuntimeError("Passwortfeld fehlt auf /sign_in")
    page.fill("input[name=email]", email)
    page.fill("input[name=password]", password)
    page.click("form[action='/sign_in'] button[type=submit]")
    page.wait_for_load_state("domcontentloaded")
    if page.locator(".wx-error").count() > 0:
        raise RuntimeError("Login fehlgeschlagen: " + page.locator(".wx-error").first.inner_text().strip())
    finish_sign_in(page, base_url)


def sign_in_link(page, base_url, link):
    page.goto(link, wait_until="domcontentloaded")
    page.wait_for_selector("#sign-in-link", timeout=20000)
    page.click("#sign-in-link button[type=submit]")
    page.wait_for_load_state("domcontentloaded")
    finish_sign_in(page, base_url)


def wait_app_ready(page, expect_text=None):
    try:
        page.wait_for_function(
            "() => !!document.querySelector('#wx-app') && !!document.querySelector('.phx-connected')",
            timeout=12000,
        )
    except Exception:  # noqa: BLE001
        pass
    if expect_text:
        try:
            page.wait_for_selector("text=" + expect_text, timeout=12000)
        except Exception:  # noqa: BLE001
            pass
    page.wait_for_timeout(900)


def create_demo(page):
    # Idempotent: vorhandene Liste "Welcome" wiederverwenden, sonst neu anlegen
    item = page.locator("#sidebar a.wx-nav", has_text="Welcome").first
    if item.count() == 0:
        page.click("summary.wx-new-button")
        name_input = page.locator("input[aria-label='New list name']")
        name_input.fill("Welcome")
        name_input.press("Enter")
        page.wait_for_timeout(900)
        item = page.locator("#sidebar a.wx-nav", has_text="Welcome").first
    if item.count() > 0:
        item.click()
        page.wait_for_timeout(700)
    if page.locator("input[aria-label='Add a to-do']").count() == 0:
        return False
    body_text = page.locator("body").inner_text()
    for title in DEMO_TODOS:
        if title in body_text:
            continue
        todo_input = page.locator("input[aria-label='Add a to-do']")
        todo_input.fill(title)
        todo_input.press("Enter")
        page.wait_for_timeout(700)
        body_text = page.locator("body").inner_text()
    # Erste Aufgabe öffnen, damit die Detailansicht im Screenshot zu sehen ist
    first = page.locator("text=" + DEMO_TODOS[0]).first
    try:
        first.click(timeout=2000)
        page.wait_for_timeout(600)
    except Exception:  # noqa: BLE001
        pass
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", required=True)
    ap.add_argument("--signin-link")
    ap.add_argument("--email")
    ap.add_argument("--password", default=os.environ.get("WX_ADMIN_PASSWORD"))
    ap.add_argument("--out-dir", default="docs")
    ap.add_argument("--json", default="/tmp/wx-ui-check.json")
    ap.add_argument("--skip-signin-create", action="store_true")
    args = ap.parse_args()
    if not args.signin_link and not (args.email and args.password):
        ap.error("--email und --password (oder WX_ADMIN_PASSWORD) oder --signin-link angeben")
    base = args.base_url.rstrip("/") + "/"
    os.makedirs(args.out_dir, exist_ok=True)
    out = {"base": base, "console_errors": [], "failed_requests": [], "layout": {}, "pwa": {}, "notes": []}
    errors, failed = [], []
    with sync_playwright() as p:
        browser = p.chromium.launch()
        ctx = browser.new_context(viewport={"width": 1440, "height": 900})
        page = ctx.new_page()
        attach_console(page, errors, failed)

        # Startseite → /sign_in
        resp = page.goto(base, wait_until="domcontentloaded")
        page.wait_for_timeout(800)
        out["home_status"] = resp.status if resp else None
        out["home_url"] = page.url
        page.screenshot(path=os.path.join(args.out_dir, "preview-signin.png"))

        if args.email and args.password:
            sign_in_password(page, base, args.email, args.password)
            out["signin_method"] = "password"
        else:
            sign_in_link(page, base, args.signin_link)
            out["signin_method"] = "link"
        wait_app_ready(page)
        out["after_signin_url"] = page.url
        made = create_demo(page)
        out["demo_created"] = made
        wait_app_ready(page, DEMO_TODOS[0])
        page.wait_for_timeout(900)
        list_url = page.url
        out["list_url"] = list_url
        page.screenshot(path=os.path.join(args.out_dir, "preview.png"))

        # Layout Desktop
        for w in WIDTHS_DESKTOP:
            page.set_viewport_size({"width": w, "height": 900})
            page.wait_for_timeout(300)
            check_layout(page, w, out["layout"], f"desktop-{w}")
        page.set_viewport_size({"width": 1440, "height": 900})
        page.wait_for_timeout(300)

        state = ctx.storage_state()
        ctx.close()

        # Mobile: Liste (eine Ansicht) + Listen-Übersicht + Sign-in
        for w in WIDTHS_MOBILE:
            mctx = browser.new_context(
                viewport={"width": w, "height": 844},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
                storage_state=state,
            )
            mpage = mctx.new_page()
            attach_console(mpage, errors, failed)
            mpage.goto(list_url, wait_until="networkidle")
            mpage.wait_for_selector("#wx-app", timeout=15000)
            wait_app_ready(mpage, DEMO_TODOS[0])
            check_layout(mpage, w, out["layout"], f"mobile-{w}")
            mctx.close()

        # Mobile Übersicht (/app) bei 390
        mctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True, device_scale_factor=3, storage_state=state)
        mpage = mctx.new_page()
        mpage.goto(urljoin(base, "app"), wait_until="networkidle")
        mpage.wait_for_selector("#wx-app", timeout=15000)
        wait_app_ready(mpage)
        check_layout(mpage, 390, out["layout"], "mobile-390-lists")
        mctx.close()

        # Mobile Sign-in-Seite
        mctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True, device_scale_factor=3)
        mpage = mctx.new_page()
        mpage.goto(urljoin(base, "sign_in"), wait_until="networkidle")
        wait_app_ready(mpage)
        check_layout(mpage, 390, out["layout"], "mobile-390-signin")
        mctx.close()

        # Preview-Mobil (390×844, 1x für klares PNG)
        mctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True, device_scale_factor=1, storage_state=state)
        mpage = mctx.new_page()
        mpage.goto(list_url, wait_until="networkidle")
        mpage.wait_for_selector("#wx-app", timeout=15000)
        wait_app_ready(mpage, DEMO_TODOS[0])
        mpage.wait_for_timeout(800)
        mpage.screenshot(path=os.path.join(args.out_dir, "preview-mobile.png"), animations="disabled")
        out["mobile_inputs"] = mpage.evaluate(
            """() => [...document.querySelectorAll('input,select,textarea')].filter(e => e.checkVisibility({checkVisibilityCSS:true, visibilityProperty:true, opacityProperty:true}) && e.getBoundingClientRect().width > 0 && e.getBoundingClientRect().height > 0).map(e => ({tag: e.tagName, type: e.type || '', fs: getComputedStyle(e).fontSize, aria: e.getAttribute('aria-label')}))"""
        )
        mctx.close()
        browser.close()

    out["console_errors"] = errors[:30]
    out["failed_requests"] = failed[:30]

    # PWA-Bausteine per HTTP + JSON + Icon-Größen
    st, ct, body = http_get(urljoin(base, "manifest.webmanifest"))
    out["pwa"]["manifest_status"] = st
    out["pwa"]["manifest_content_type"] = ct
    manifest = {}
    if st == 200:
        try:
            manifest = json.loads(body)
        except Exception as e:  # noqa: BLE001
            out["pwa"]["manifest_error"] = str(e)
    out["pwa"]["manifest"] = manifest
    icons = []
    for icon in manifest.get("icons", []) if isinstance(manifest, dict) else []:
        ist, ict, _ = http_get(urljoin(base, icon.get("src", "")))
        icons.append({"src": icon.get("src"), "sizes": icon.get("sizes"), "purpose": icon.get("purpose"), "status": ist, "content_type": ict})
    out["pwa"]["icons"] = icons
    for name in ["apple-touch-icon.png", "icon-192.png", "icon-512.png", "icon-maskable-512.png", "favicon.svg", "favicon.ico"]:
        ist, ict, _ = http_get(urljoin(base, name))
        out["pwa"].setdefault("files", {})[name] = {"status": ist, "content_type": ict}
    out["pwa"]["sw_status"] = http_get(urljoin(base, "sw.js"))[0]
    out["pwa"]["service_worker_in_html"] = False
    out["pwa"]["manifest_fields_ok"] = bool(
        isinstance(manifest, dict)
        and manifest.get("name")
        and manifest.get("short_name")
        and manifest.get("start_url")
        and manifest.get("display") == "standalone"
        and manifest.get("theme_color")
        and manifest.get("background_color")
    )
    out["pwa"]["icons_ok"] = all(i["status"] == 200 and i["content_type"].startswith("image/") for i in icons) and len(icons) >= 3

    # Icon-Dimensionen im Browser prüfen
    try:
        with sync_playwright() as p:
            b = p.chromium.launch()
            pg = b.new_page()
            pg.goto(urljoin(base, "sign_in"), wait_until="domcontentloaded")
            dims = pg.evaluate(
                """async () => {
                    const names = ['icon-192.png','icon-512.png','icon-maskable-512.png','apple-touch-icon.png','favicon.ico'];
                    const res = {};
                    for (const n of names) {
                        res[n] = await new Promise((resolve) => {
                            const img = new Image();
                            img.onload = () => resolve({w: img.naturalWidth, h: img.naturalHeight});
                            img.onerror = () => resolve({error: true});
                            img.src = '/' + n;
                        });
                    }
                    const meta = {};
                    for (const m of document.querySelectorAll('meta')) { const k = m.getAttribute('name') || m.getAttribute('property'); if (k) meta[k] = m.getAttribute('content'); }
                    const links = {};
                    for (const l of document.querySelectorAll('link')) { const r = l.getAttribute('rel'); if (r) links[r] = l.getAttribute('href'); }
                    return {dims: res, meta, links, title: document.title};
                }"""
            )
            out["pwa"]["browser"] = dims
            b.close()
    except Exception as e:  # noqa: BLE001
        out["pwa"]["browser_error"] = str(e)

    with open(args.json, "w", encoding="utf-8") as fh:
        json.dump(out, fh, indent=2, ensure_ascii=False)

    layout_fail = [k for k, v in out["layout"].items() if not v["ok"]]
    print(json.dumps({
        "signin_method": out.get("signin_method"),
        "signin_ok": out.get("after_signin_url", "").find("/app") >= 0,
        "demo_created": out.get("demo_created"),
        "layout_failures": layout_fail,
        "console_errors": out["console_errors"],
        "failed_requests": out["failed_requests"],
        "manifest": out["pwa"].get("manifest_status"),
        "manifest_fields_ok": out["pwa"].get("manifest_fields_ok"),
        "icons_ok": out["pwa"].get("icons_ok"),
        "sw_status": out["pwa"].get("sw_status"),
        "layout": {k: {"ok": v["ok"], "scrollWidth": v["scrollWidth"], "innerWidth": v["innerWidth"],
                       "badCount": v["badCount"], "smallInputs": len(v["smallInputs"]),
                       "overflowX": v["overflowX"], "overscrollBehaviorX": v["overscrollBehaviorX"]}
                   for k, v in out["layout"].items()},
    }, indent=2, ensure_ascii=False))
    if layout_fail or out.get("after_signin_url", "").find("/app") < 0:
        sys.exit(1)


if __name__ == "__main__":
    main()
