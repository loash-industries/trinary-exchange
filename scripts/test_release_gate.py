#!/usr/bin/env python3
"""Scenario tests for release_gate.py, run in a throwaway clone of this repo.

    python3 -m unittest scripts/test_release_gate.py

The graph here: triex and warehouse_receipts each depend on multicoin (local),
and triex_hub_operator_adapter depends on all three but is immutable (its
UpgradeCap was consumed by fee_policy::pin_operator_adapter), so it is never
proposed. The fixtures are the real live records; the clone turns autoPropose
on for the three releasable packages so the scenarios exercise proposals even
while the real records still have it off.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENV = "live"
RELEASABLE = ("multicoin", "triex", "warehouse_receipts")
ADAPTER = "triex_hub_operator_adapter"


def run(cwd, *args, check=True):
    return subprocess.run(args, cwd=cwd, check=check, capture_output=True, text=True)


class IndependentReleases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "trinary-exchange"
        run(ROOT.parent, "git", "clone", "-q", "--depth", "1", f"file://{ROOT}", str(self.repo))
        # Test the working tree's script and records, not only what's committed.
        for rel in ("scripts/release_gate.py", f"deployments/{ENV}.json"):
            (self.repo / rel).write_text((ROOT / rel).read_text())
        path = self.repo / f"deployments/{ENV}.json"
        data = json.loads(path.read_text())
        for pkg in RELEASABLE:
            data["packages"][pkg]["autoPropose"] = True
        # Start every scenario with nothing unreleased, whatever this commit changes.
        for pkg in RELEASABLE + (ADAPTER,):
            data["packages"][pkg]["sourceHash"] = self.gate("source-hash", pkg).stdout.strip()
        path.write_text(json.dumps(data, indent=2) + "\n")
        self.git("add", "-A")
        self.commit("test: working tree")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return run(self.repo, "git", *args).stdout.strip()

    def commit(self, msg):
        run(
            self.repo,
            "git",
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            msg,
        )

    def gate(self, *args, check=True):
        p = run(self.repo, sys.executable, "scripts/release_gate.py", *args, check=False)
        if check and p.returncode != 0:
            self.fail(f"release_gate {' '.join(args)} failed: {p.stderr}")
        return p

    def changed(self, base):
        p = self.gate("changed", "--base", base)
        return {
            (c["env"], c["package"]): c["blockedBy"]
            for c in json.loads(p.stdout)
            if c["env"] == ENV
        }

    def touch(self, pkg, msg=None):
        f = sorted((self.repo / f"packages/{pkg}/sources").rglob("*.move"))[0]
        f.write_text(f.read_text() + "\n// change\n")
        self.git("add", "-A")
        self.commit(msg or f"change {pkg}")

    def next_version(self, pkg):
        data = json.loads((self.repo / f"deployments/{ENV}.json").read_text())
        return data["packages"][pkg]["version"] + 1

    def record(self, pkg, version):
        self.gate(
            "record",
            "--env",
            ENV,
            "--package",
            pkg,
            "--published-at",
            f"0x{version:064x}",
            "--version",
            str(version),
            "--tx-digest",
            "TX",
            "--upgrade-digest",
            "00",
            "--commit",
            "HEAD",
            "--toolchain",
            "1.86.0",
        )
        self.git("add", "-A")
        self.commit(f"records {pkg} v{version}")

    def test_package_dir_takes_directory_name(self):
        for name in RELEASABLE + (ADAPTER,):
            self.assertEqual(self.gate("package-dir", name).stdout.strip(), name)
        self.assertNotEqual(self.gate("package-dir", "nope", check=False).returncode, 0)

    def test_nothing_changed_proposes_nothing(self):
        self.assertEqual(self.changed("HEAD"), {})

    def test_records_match_the_published_sources(self):
        # Every recorded sourceHash is the hash of the source at its sourceCommit.
        # Needs full history, so it reads the real repo, not the shallow clone.
        records = json.loads((ROOT / f"deployments/{ENV}.json").read_text())["packages"]
        for pkg in RELEASABLE + (ADAPTER,):
            rec = records[pkg]
            p = run(ROOT, sys.executable, "scripts/release_gate.py",
                    "source-hash", pkg, "--rev", rec["sourceCommit"])
            self.assertEqual(p.stdout.strip(), rec["sourceHash"], pkg)

    def test_adding_an_env_is_not_a_change(self):
        # [environments] only names chains; a new env (ptu) must not make every
        # recorded live release look stale.
        base = self.git("rev-parse", "HEAD")
        for pkg in RELEASABLE:
            f = self.repo / f"packages/{pkg}/Move.toml"
            f.write_text(f.read_text().replace("[environments]\n", '[environments]\nnew_env = "4c78adac"\n'))
        self.git("add", "-A")
        self.commit("add an env")
        self.assertEqual(self.changed(base), {})

    def test_other_manifest_changes_still_count(self):
        base = self.git("rev-parse", "HEAD")
        f = self.repo / "packages/multicoin/Move.toml"
        f.write_text(f.read_text().replace('version = "0.0.1"', 'version = "0.0.2"'))
        self.git("add", "-A")
        self.commit("bump manifest version")
        self.assertIn((ENV, "multicoin"), self.changed(base))

    def test_multicoin_releases_alone(self):
        base = self.git("rev-parse", "HEAD")
        self.touch("multicoin")

        # The push proposes multicoin only; its dependents are left alone.
        self.assertEqual(self.changed(base), {(ENV, "multicoin"): []})
        self.gate("check", "--env", ENV, "--package", "multicoin")

        before_records = self.git("rev-parse", "HEAD")
        self.record("multicoin", self.next_version("multicoin"))
        rec = json.loads((self.repo / f"deployments/{ENV}.json").read_text())["packages"]
        self.assertEqual(rec["multicoin"]["linked"], {})

        # Recording multicoin doesn't make triex or warehouse_receipts a release:
        # they have no changes of their own and keep their old linkage.
        self.assertEqual(self.changed(before_records), {})
        for pkg in ("triex", "warehouse_receipts"):
            p = self.gate("check", "--env", ENV, "--package", pkg, check=False)
            self.assertNotEqual(p.returncode, 0)
            self.assertIn("is unchanged since its last release", p.stderr)
            # Relinking stays possible, on purpose.
            self.gate("check", "--env", ENV, "--package", pkg, "--allow-unchanged")

    def test_dependent_with_own_changes_waits_for_its_dependency(self):
        base = self.git("rev-parse", "HEAD")
        self.touch("multicoin")
        self.touch("triex")

        # Both changed in one push: triex is blocked until multicoin is out.
        self.assertEqual(
            self.changed(base),
            {(ENV, "multicoin"): [], (ENV, "triex"): ["multicoin"]},
        )
        p = self.gate("check", "--env", ENV, "--package", "triex", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Release them first: multicoin", p.stderr)

        # multicoin's records merge unblocks triex, which has changes of its own;
        # warehouse_receipts, which has none, still isn't proposed.
        before_records = self.git("rev-parse", "HEAD")
        self.record("multicoin", self.next_version("multicoin"))
        self.assertEqual(self.changed(before_records), {(ENV, "triex"): []})
        self.gate("check", "--env", ENV, "--package", "triex")

    def test_immutable_adapter_is_never_proposed(self):
        base = self.git("rev-parse", "HEAD")
        self.touch(ADAPTER)
        self.assertEqual(self.changed(base), {})

    def test_auto_propose_false_is_skipped(self):
        base = self.git("rev-parse", "HEAD")
        path = self.repo / f"deployments/{ENV}.json"
        data = json.loads(path.read_text())
        data["packages"]["multicoin"]["autoPropose"] = False
        path.write_text(json.dumps(data, indent=2) + "\n")
        self.git("add", "-A")
        self.commit("opt out")
        self.touch("multicoin")
        self.assertEqual(self.changed(base), {})

    def test_record_refuses_a_skipped_version(self):
        skipped = self.next_version("triex") + 1
        p = self.gate("record", "--env", ENV, "--package", "triex",
                      "--published-at", "0x1", "--version", str(skipped), "--tx-digest", "TX",
                      "--upgrade-digest", "00", "--commit", "HEAD", "--toolchain", "1.86.0",
                      check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn(f"refusing to record version {skipped}", p.stderr)


if __name__ == "__main__":
    os.environ.pop("GITHUB_OUTPUT", None)
    unittest.main()
