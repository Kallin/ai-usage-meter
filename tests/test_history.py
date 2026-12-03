import json
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from threading import Barrier
from unittest.mock import patch

import usage
from tests.test_usage import FixtureHome, NOW, PROJECT


class HistoryTests(FixtureHome):
    def write_claude(self, at, weekly, five=12, reset=NOW + 9000):
        self.claude.parent.mkdir(parents=True, exist_ok=True)
        data = {"at": at, "seven_day": weekly, "five_hour": five, "seven_day_resets_at": reset}
        self.claude.write_text(json.dumps(data), encoding="utf-8")

    def poll(self, now=NOW, full=False):
        with patch.object(usage.time, "time", return_value=now):
            return usage.collect_snapshot("Claude", home=self.home, full_history=full)

    def test_only_changed_readings_and_sorted_late_arrivals(self):
        for at, used in [(NOW - 600, 21), (NOW, 25), (NOW, 25), (NOW, 26), (NOW - 300, 21)]:
            self.write_claude(at, used)
            self.poll()
        weekly, five = usage.read_history(self.home, NOW)
        self.assertEqual([s["used_percent"] for s in weekly["samples"]], [21, 21, 25, 26])
        self.assertEqual([s["as_of"] for s in five["samples"]],
                         [usage.utc_iso(NOW - 600), usage.utc_iso(NOW - 300), usage.utc_iso(NOW)])

    def test_retention_prunes_even_during_a_filtered_refresh(self):
        cutoff = NOW - usage.RETENTION
        for at in [cutoff - 1, cutoff, NOW]:
            self.write_claude(at, 20)
            self.poll(at)
        with patch.object(usage.time, "time", return_value=NOW + 1):
            usage.collect_usage("ChatGPT", home=self.home)
        with closing(sqlite3.connect(usage.history_path(self.home))) as db:
            self.assertEqual(db.execute("SELECT DISTINCT as_of FROM samples").fetchall(),
                             [(usage.utc_iso(NOW),)])
        self.write_claude(cutoff, 22)
        self.poll(NOW + 1)
        weekly, _ = usage.read_history(self.home, NOW + 1)
        self.assertEqual(len(weekly["samples"]), 1)

    def test_rate_uses_final_correction_at_first_timestamp(self):
        for at, used in [(NOW - 1800, 45), (NOW - 1800, 50), (NOW, 60)]:
            self.write_claude(at, used)
            snap = self.poll(at)
        self.assertEqual(snap["pools"][0]["burn_rate_pph"], 20)

    def test_export_during_first_transaction_reads_empty_committed_history(self):
        path = usage.history_path(self.home)
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute(usage.CREATE_SAMPLES)
            self.assertEqual(usage.read_history(self.home, NOW), [])

    def test_reset_starts_new_rate_segment(self):
        for at, used in [(NOW - 3300, 92), (NOW - 2400, 98), (NOW - 1200, 4)]:
            self.write_claude(at, used)
            fresh = self.poll(at)
        self.assertEqual(fresh["pools"][0]["burn_status"], "insufficient_data")
        self.write_claude(NOW, 10)
        snap = self.poll(full=True)
        self.assertEqual([s["segment"] for s in snap["history"][0]["samples"]], [0, 0, 1, 1])
        self.assertEqual(snap["pools"][0]["burn_rate_pph"], 18)
        self.assertEqual(snap["pools"][0]["runs_out_in_seconds"], 5 * 3600)
        self.assertIs(snap["pools"][0]["runs_out_before_reset"], False)

    def test_unknown_reading_creates_gap(self):
        for at, used in [(NOW - 3600, 13), (NOW - 600, None), (NOW, 18)]:
            self.write_claude(at, used)
            snap = self.poll(at, full=True)
            if used is None:
                self.assertEqual(snap["pools"][0]["burn_status"], "unknown")
        self.assertEqual(snap["pools"][0]["burn_status"], "insufficient_data")
        samples = snap["history"][0]["samples"]
        self.assertIsNone(samples[1]["used_percent"])
        self.assertGreater(samples[2]["segment"], samples[0]["segment"])
        self.assertEqual(snap["pools"][1]["burn_rate_pph"], 0)

    def test_rate_uses_only_last_hour_and_eta_accounts_for_age(self):
        for at, used in [(NOW - 3601, 1), (NOW - 3300, 40), (NOW - 300, 65)]:
            self.write_claude(at, used)
            self.poll(at)
        row = self.poll(full=True)["pools"][0]
        self.assertEqual(row["burn_rate_pph"], 30)
        self.assertEqual(row["runs_out_in_seconds"], 3900)
        self.assertIs(row["runs_out_before_reset"], True)
        self.write_claude(NOW - 300, 65, reset=NOW + 3900)
        self.assertIs(self.poll()["pools"][0]["runs_out_before_reset"], False)

    def test_short_span_then_idle_then_stale(self):
        for at in (NOW - 300, NOW - 290):
            self.write_claude(at, 4)
            snap = self.poll(at)
        self.assertEqual(snap["pools"][0]["burn_status"], "insufficient_data")
        self.write_claude(NOW, 4)
        row = self.poll()["pools"][0]
        self.assertEqual(row["burn_rate_pph"], 0)
        self.assertIsNone(row["runs_out_in_seconds"])
        self.assertIs(row["runs_out_before_reset"], False)
        row = self.poll(NOW + 901)["pools"][0]
        self.assertEqual(row["burn_status"], "stale")
        self.assertIsNone(row["burn_rate_pph"])
        self.assertIsNone(row["runs_out_before_reset"])

    def test_unknown_reset_still_allows_projection(self):
        for at, used in ((NOW - 600, 50), (NOW, 55)):
            self.write_claude(at, used, reset=None)
            snap = self.poll(at)
        self.assertEqual(snap["pools"][0]["runs_out_in_seconds"], 5400)
        self.assertIsNone(snap["pools"][0]["runs_out_before_reset"])

    def test_already_out_and_expired_reset(self):
        self.write_claude(NOW - 600, 90)
        self.poll()
        self.write_claude(NOW, 100)
        row = self.poll()["pools"][0]
        self.assertEqual(row["runs_out_in_seconds"], 0)
        self.assertIs(row["runs_out_before_reset"], True)
        self.write_claude(NOW, 95, reset=NOW - 1)
        row = self.poll()["pools"][0]
        self.assertEqual(row["burn_status"], "stale")
        self.assertIsNone(row["runs_out_in_seconds"])

    def test_concurrent_identical_refreshes(self):
        self.write_claude(NOW, 5)
        rows = usage.read_claude(self.claude, NOW)
        gate = Barrier(2)

        def record():
            gate.wait(timeout=2)
            usage.record_history(self.home, rows, NOW, True, None)

        with ThreadPoolExecutor(max_workers=2) as workers:
            futures = [workers.submit(record) for _ in range(2)]
            for future in futures:
                future.result(timeout=5)
        self.assertEqual([len(g["samples"]) for g in usage.read_history(self.home, NOW)], [1, 1])

    def test_history_failure_preserves_provider_reading(self):
        self.write_claude(NOW, 24)
        path = usage.history_path(self.home)
        path.parent.mkdir(parents=True)
        path.write_bytes(b"damaged file")
        row = self.poll()["pools"][0]
        self.assertEqual(row["used_percent"], 24)
        self.assertIsNone(row["burn_rate_pph"])
        self.assertIn("History unavailable", row["note"])
        self.assertEqual(path.read_bytes(), b"damaged file")

    def test_history_export_does_not_poll_and_matches_snapshot(self):
        self.assertEqual(json.loads(self.run_script("usage.py", "--history").stdout), [])
        self.assertFalse(usage.history_path(self.home).exists())
        self.assertEqual(self.count_calls(), 0)
        self.install_claude()
        self.install_codex()
        snap = json.loads(self.run_script("usage.py", "--snapshot").stdout)
        self.assertEqual(len(snap["pools"]), 7)
        self.assertTrue(snap["history"])
        self.assertEqual(json.loads(self.run_script("usage.py", "--history").stdout), snap["history"])
        self.assertEqual(self.count_calls(), 1)

    def test_preview_fixture_rates_match_history(self):
        for fixture in ("ordinary-day", "bad-day"):
            snap = json.loads((PROJECT / "fixtures" / (fixture + ".json")).read_text())
            now = usage.timestamp(snap["refreshed_at"])
            for row in snap["pools"]:
                series, = (s for s in snap["history"] if all(s[k] == row[k] for k in usage.ALLOWANCE_KEY))
                copy = dict(row)
                usage.apply_burn(copy, series["samples"], now)
                self.assertEqual(copy, row)
            risky = [r for r in snap["pools"] if r["state"] != "out" and r["runs_out_before_reset"]]
            self.assertEqual(len(risky), int(fixture == "bad-day"))
