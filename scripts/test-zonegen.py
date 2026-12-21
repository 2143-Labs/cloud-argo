#!/usr/bin/env python3
"""Offline test of charts/cloud-dns/files/zonegen.py's native DNS-01 rendering.

Loads zonegen as a module, replaces its Kubernetes API read (`_get`) with
canned Challenge lists, and checks which `_acme-challenge` TXT records each
zone gets. Stdlib unittest only: `python3 scripts/test-zonegen.py`.
"""

import importlib.util
import os
import sys
import tempfile
import unittest
import urllib.error
import zlib
from pathlib import Path

sys.dont_write_bytecode = True
ZONEGEN = Path(__file__).resolve().parent.parent / "charts/cloud-dns/files/zonegen.py"

os.environ.update(
    {
        "TENANT_ZONE": "cloud.2143.me",
        "STATIC_ZONES": "sunspot.pet",
        "CHALLENGE_ZONES": "sunspot.pet",
        "ADDRESSES": "2.25.220.79,31.132.60.154",
    }
)
spec = importlib.util.spec_from_file_location("zonegen", ZONEGEN)
zg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(zg)

KEY_A = "A" * 43
KEY_B = "b_-" + "9" * 40


def challenge(dns_name="sunspot.pet", key=KEY_A, *, group="acme-native.2143.me",
              solver="native-txt", type_="DNS-01", state="pending", deleting=False):
    meta = {"name": f"c-{dns_name}"}
    if deleting:
        meta["deletionTimestamp"] = "2026-01-01T00:00:00Z"
    return {
        "metadata": meta,
        "spec": {
            "type": type_,
            "dnsName": dns_name,
            "key": key,
            "solver": {"dns01": {"webhook": {"groupName": group, "solverName": solver}}},
        },
        "status": {"state": state},
    }


class ZonegenTest(unittest.TestCase):
    def setUp(self):
        self._saved = (zg._get, zg.CHALLENGE_ZONES, zg.ZONE_DIR, zg.wildcard_tenants)
        self.tmp = tempfile.TemporaryDirectory()
        zg.ZONE_DIR = self.tmp.name
        zg.CHALLENGE_ZONES = ["sunspot.pet"]
        self.calls = 0

    def tearDown(self):
        zg._get, zg.CHALLENGE_ZONES, zg.ZONE_DIR, zg.wildcard_tenants = self._saved
        self.tmp.cleanup()

    def serve(self, *items):
        def fake_get(path):
            self.calls += 1
            self.assertEqual(path, zg.CHALLENGES)
            return {"items": list(items)}
        zg._get = fake_get

    def test_valid_challenge_and_two_keys(self):
        self.serve(challenge(key=KEY_A))
        self.assertEqual(zg.dns01_challenges(), {"sunspot.pet": [("_acme-challenge", KEY_A)]})

        self.serve(challenge(key=KEY_B), challenge(key=KEY_A))
        records = zg.dns01_challenges()["sunspot.pet"]
        self.assertEqual(records, [("_acme-challenge", KEY_A), ("_acme-challenge", KEY_B)])
        lines = zg.render_static("sunspot.pet", records).splitlines()
        self.assertEqual(lines[6:], [
            f'_acme-challenge 60 TXT "{KEY_A}"',
            f'_acme-challenge 60 TXT "{KEY_B}"',
        ])

    def test_subdomain_owner_is_relative(self):
        self.serve(challenge(dns_name="foo.sunspot.pet"))
        self.assertEqual(zg.dns01_challenges(), {"sunspot.pet": [("_acme-challenge.foo", KEY_A)]})

    def test_ignored_challenges(self):
        ignored = [
            challenge(solver="desec"),
            challenge(group="acme.2143.me"),
            challenge(group="acme.example.com"),
            challenge(type_="HTTP-01"),
            challenge(dns_name="cloud.2143.me"),
            challenge(dns_name="notsunspot.pet"),
            challenge(state="valid"),
            challenge(state="invalid"),
            challenge(state="expired"),
            challenge(state="errored"),
            challenge(deleting=True),
            challenge(dns_name="Sunspot.pet"),
            challenge(dns_name="*.sunspot.pet"),
            challenge(dns_name="bad_name.sunspot.pet"),
            challenge(dns_name="sunspot.pet."),
            challenge(dns_name="-x.sunspot.pet"),
            challenge(key="A" * 42),
            challenge(key="A" * 44),
            challenge(key="A" * 42 + "="),
            challenge(key="A" * 42 + '"'),
            challenge(key=None),
            {"metadata": {}, "spec": {}},
            {},
        ]
        self.serve(*ignored)
        self.assertEqual(zg.dns01_challenges(), {})

    def test_empty_challenge_zones_skips_api(self):
        zg.CHALLENGE_ZONES = []
        self.serve(challenge())
        self.assertEqual(zg.dns01_challenges(), {})
        self.assertEqual(self.calls, 0)

    def test_api_failure_returns_none(self):
        def boom(path):
            raise urllib.error.URLError("down")
        zg._get = boom
        self.assertIsNone(zg.dns01_challenges())

    def test_deterministic_order(self):
        items = [challenge(key=KEY_B), challenge(key=KEY_A), challenge(key=KEY_B)]
        self.serve(*items)
        first = zg.render_static("sunspot.pet", zg.dns01_challenges()["sunspot.pet"])
        self.serve(*reversed(items))
        second = zg.render_static("sunspot.pet", zg.dns01_challenges()["sunspot.pet"])
        self.assertEqual(first, second)
        self.assertEqual(first.count(" TXT "), 2)

    def test_existing_owner_is_not_shadowed(self):
        records = [("_acme-challenge.alice", KEY_A), ("_acme-challenge.bob", KEY_B)]
        text = zg.render_tenant(["alice"], records)
        self.assertIn("_acme-challenge.alice 300 CNAME _acme-challenge.alice.acme.2143.me.", text)
        self.assertNotIn(f'_acme-challenge.alice 60 TXT "{KEY_A}"', text)
        self.assertIn(f'_acme-challenge.bob 60 TXT "{KEY_B}"', text)
        self.assertTrue(zg.sane_tenant(text, ["alice"]))

    def test_existing_tenants_counts_cnames_only(self):
        text = zg.render_tenant(["alice", "bob"], [("_acme-challenge.carol", KEY_A)])
        with open(zg.zone_file(zg.TENANT_ZONE), "w", encoding="ascii") as fh:
            fh.write(text)
        self.assertEqual(zg.existing_tenants(), 2)

    def test_no_challenges_is_byte_identical(self):
        base0 = "\n".join(zg.base_lines("sunspot.pet", 0)) + "\n"
        serial = zlib.crc32(base0.encode()) & 0xFFFFFFFF or 1
        previous = "\n".join(zg.base_lines("sunspot.pet", serial)) + "\n"
        self.assertEqual(zg.render_static("sunspot.pet", []), previous)
        self.assertEqual(zg.render_static("sunspot.pet"), previous)
        self.assertEqual(len(previous.splitlines()), 6)
        self.assertNotEqual(zg.render_static("sunspot.pet", [("_acme-challenge", KEY_A)]), previous)

    def test_cycle_keeps_zone_on_challenge_api_failure(self):
        zg.wildcard_tenants = lambda: []
        path = zg.zone_file("sunspot.pet")
        with open(path, "w", encoding="ascii") as fh:
            fh.write("kept\n")

        def boom(path):
            raise urllib.error.URLError("down")
        zg._get = boom
        self.assertEqual(zg.cycle(once=True), 0)
        self.assertEqual(Path(path).read_text(), "kept\n")

        self.serve(challenge())
        self.assertEqual(zg.cycle(once=True), 0)
        self.assertIn(f'_acme-challenge 60 TXT "{KEY_A}"', Path(path).read_text())


if __name__ == "__main__":
    unittest.main()
