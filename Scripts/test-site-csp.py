#!/usr/bin/env python3
"""The site's Content-Security-Policy (deploy/nginx/default.conf) must fit its pages.

A policy that no longer matches the page breaks it quietly: the inline script is
blocked, or a font never loads, and only the browser console says so.
"""
import base64
import hashlib
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent
CONF = (ROOT / "deploy/nginx/default.conf").read_text()
PAGES = {name: (ROOT / "site" / name).read_text() for name in ("index.html", "404.html")}


def policy() -> dict:
    value = re.search(r'set \$csp "([^"]+)";', CONF).group(1)
    return {d.split()[0]: d.split()[1:] for d in value.split("; ")}


class SiteCSP(unittest.TestCase):
    def test_scripts_are_exactly_the_hashed_ones(self):
        hashes = set()
        for name, html in PAGES.items():
            for attrs, body in re.findall(r"<script([^>]*)>(.*?)</script>", html, re.S):
                self.assertNotIn("src", attrs, name)
                digest = hashlib.sha256(body.encode()).digest()
                hashes.add("'sha256-" + base64.b64encode(digest).decode() + "'")
            self.assertIsNone(re.search(r"<[^>]+\son[a-z]+=", html), f"{name}: inline handler")
            self.assertNotIn("javascript:", html, name)
        # 'self' is the proxy's visitor-count script; it is not in these files.
        self.assertEqual(set(policy()["script-src"]), hashes | {"'self'"})

    def test_the_proxys_visitor_count_can_load_and_report(self):
        self.assertIn("'self'", policy()["script-src"])
        self.assertEqual(policy()["connect-src"], ["'self'"])

    def test_stylesheets_come_from_allowed_origins(self):
        for name, html in PAGES.items():
            for tag in re.findall(r"<link[^>]+>", html):
                if "stylesheet" in tag:
                    origin = re.match(r"https://[^/]+", re.search(r'href="([^"]+)"', tag).group(1))
                    self.assertIn(origin.group(0), policy()["style-src"], name)

    def test_media_and_images_are_local(self):
        for name, html in PAGES.items():
            for src in re.findall(r'\s(?:src|poster)="([^"]+)"', html):
                self.assertTrue(src.startswith("/") and not src.startswith("//"), f"{name}: {src}")

    def test_default_is_deny_and_nothing_unsafe_for_scripts(self):
        p = policy()
        self.assertEqual(p["default-src"], ["'none'"])
        for directive in ("base-uri", "form-action", "frame-ancestors"):
            self.assertEqual(p[directive], ["'none'"])
        self.assertFalse([v for v in p["script-src"] if "unsafe" in v or "*" in v])

    def test_every_page_location_sends_it(self):
        for location in ("location = /404.html {", "location / {"):
            block = CONF.split(location, 1)[1].split("}", 1)[0]
            self.assertIn("add_header Content-Security-Policy $csp always;", block, location)


if __name__ == "__main__":
    unittest.main()
