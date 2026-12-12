import json
import os
import sqlite3
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from threading import Barrier
from unittest.mock import patch

import usage
from tests.test_usage import FixtureHome, NOW, PROJECT


class HistoryTests(FixtureHome):
    def write_claude(self, at, weekly, five=12, reset=NOW + 9000):
        self.claude.parent.mkdir(parents=True, exist_ok=True)
        data = {"at": at, "seven_day": weekly, "five_hour": five,
                "seven_day_resets_at": reset, "five_hour_resets_at": reset}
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
            self.write_claude(at, weekly=0, five=used)
            fresh = self.poll(at)
        self.assertEqual(fresh["pools"][1]["burn_status"], "insufficient_data")
        self.write_claude(NOW, weekly=0, five=10)
        snap = self.poll(full=True)
        self.assertEqual([s["segment"] for s in snap["history"][1]["samples"]], [0, 0, 1, 1])
        five = snap["pools"][1]
        self.assertEqual(five["burn_rate_pph"], 18)
        self.assertEqual(five["runs_out_in_seconds"], 5 * 3600)
        self.assertEqual(five["projection_window_hours"], 1)
        self.assertIs(five["runs_out_before_reset"], False)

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
            self.write_claude(at, weekly=0, five=used)
            self.poll(at)
        row = self.poll(full=True)["pools"][1]
        self.assertEqual(row["burn_rate_pph"], 30)
        self.assertEqual(row["runs_out_in_seconds"], 3900)
        self.assertIs(row["runs_out_before_reset"], True)
        self.write_claude(NOW - 300, weekly=0, five=65, reset=NOW + 3900)
        row = self.poll()["pools"][1]
        self.assertIs(row["runs_out_before_reset"], False)
        self.assertFalse(row["at_risk"])

    def test_one_busy_hour_reports_weekly_burn_without_projection_or_risk(self):
        for at, used in [(NOW - 3600, 11.75), (NOW, 13)]:
            self.write_claude(at, used, reset=NOW + 6 * 86400)
            weekly = self.poll(at)["pools"][0]
        self.assertEqual(weekly["burn_rate_pph"], 1.25)
        self.assertEqual(weekly["burn_status"], "measured")
        self.assertIsNone(weekly["projection_rate_pph"])
        self.assertIsNone(weekly["projection_window_hours"])
        self.assertIsNone(weekly["runs_out_in_seconds"])
        self.assertIsNone(weekly["runs_out_before_reset"])
        self.assertFalse(weekly["at_risk"])
        self.assertIn("too little history", weekly["at_risk_reason"])

    def test_weekly_projection_starts_at_exactly_six_hours(self):
        for at, used in [(NOW - 6 * 3600, 1), (NOW - 3600, 11.75), (NOW - 1, 13)]:
            self.write_claude(at, used, reset=NOW + 6 * 86400)
            weekly = self.poll(at)["pools"][0]
        self.assertIsNone(weekly["projection_rate_pph"])
        self.assertFalse(weekly["at_risk"])

        self.write_claude(NOW, 13, reset=NOW + 6 * 86400)
        weekly = self.poll()["pools"][0]
        self.assertEqual(weekly["burn_rate_pph"], 1.25)
        self.assertEqual(weekly["projection_rate_pph"], 2)
        self.assertEqual(weekly["projection_window_hours"], 24)
        self.assertEqual(weekly["runs_out_in_seconds"], 87 * 3600 // 2)
        self.assertTrue(weekly["runs_out_before_reset"])
        self.assertTrue(weekly["at_risk"])

    def test_weekly_projection_uses_day_even_when_the_last_hour_is_flat(self):
        for hours, used in [(25, 1), (24, 22), (1, 70), (0, 70)]:
            self.write_claude(NOW - hours * 3600, used, five=used, reset=NOW + 16 * 3600)
            self.poll(NOW - hours * 3600)
        for full in (True, False):
            weekly, five = self.poll(full=full)["pools"]
            self.assertEqual((weekly["burn_rate_pph"], weekly["projection_rate_pph"]), (0, 2))
            self.assertEqual((weekly["projection_window_hours"], weekly["runs_out_in_seconds"]), (24, 15 * 3600))
            self.assertTrue(weekly["at_risk"])
            self.assertIn("out in about 15 h, before", weekly["at_risk_reason"])
            self.assertEqual((five["projection_window_hours"], five["projection_rate_pph"]), (1, 0))
            self.assertFalse(five["at_risk"])

    def test_daily_pace_can_overrule_a_short_spike_and_work_without_an_hourly_rate(self):
        for hours, used in [(24, 45), (8, 46), (1, 46), (0, 57)]:
            self.write_claude(NOW - hours * 3600, used, reset=NOW + 8 * 3600)
            self.poll(NOW - hours * 3600)
        weekly = self.poll()["pools"][0]
        self.assertEqual((weekly["burn_rate_pph"], weekly["projection_rate_pph"]), (11, 0.5))
        self.assertFalse(weekly["at_risk"])
        self.write_claude(NOW + 7200, 60, reset=NOW + 10 * 86400)
        weekly = self.poll(NOW + 7200)["pools"][0]
        self.assertIsNone(weekly["burn_rate_pph"])
        self.assertEqual(weekly["projection_window_hours"], 24)
        self.assertTrue(weekly["at_risk"])

    def test_threshold_and_out_with_too_little_history(self):
        for used, reached, risk in [(89.9, False, False), (90, False, True), (99, False, True),
                                   (100, False, False), (92, True, False), (None, False, False)]:
            row = usage.pool_row("Claude", "Fable", "weekly", NOW, used=used, as_of=NOW, reached=reached)
            usage.apply_burn(row, [], NOW)
            self.assertIs(row["at_risk"], risk)
            self.assertIsNone(row["projection_window_hours"])
            reason = row["at_risk_reason"]
            self.assertIn("reset unknown", reason)
            if row["state"] == "out":
                self.assertIn("already out", reason)
            elif used is not None:
                self.assertIn("too little history", reason)
                if risk:
                    self.assertIn(usage.percent_text(used), reason)

    def test_short_span_then_idle_then_stale(self):
        for at in (NOW - 300, NOW - 290):
            self.write_claude(at, weekly=0, five=4)
            snap = self.poll(at)
        self.assertEqual(snap["pools"][1]["burn_status"], "insufficient_data")
        self.write_claude(NOW, weekly=0, five=4)
        row = self.poll()["pools"][1]
        self.assertEqual(row["burn_rate_pph"], 0)
        self.assertIsNone(row["runs_out_in_seconds"])
        self.assertIs(row["runs_out_before_reset"], False)
        row = self.poll(NOW + 901)["pools"][1]
        self.assertEqual(row["burn_status"], "stale")
        self.assertIsNone(row["burn_rate_pph"])
        self.assertIsNone(row["runs_out_before_reset"])
        self.assertFalse(row["at_risk"])
        self.assertIn("stale", row["at_risk_reason"])

    def test_unknown_reset_still_allows_projection(self):
        for at, used in ((NOW - 600, 50), (NOW, 55)):
            self.write_claude(at, weekly=0, five=used, reset=None)
            five = self.poll(at)["pools"][1]
        self.assertEqual(five["runs_out_in_seconds"], 5400)
        self.assertIsNone(five["runs_out_before_reset"])
        self.assertFalse(five["at_risk"])
        self.assertIn("reset unknown", five["at_risk_reason"])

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
        self.write_claude(NOW - 600, 95, reset=NOW - 1)
        row = self.poll()["pools"][0]
        self.assertEqual(row["burn_status"], "stale")
        self.assertFalse(row["at_risk"])
        self.assertIn("reset since last reading", row["at_risk_reason"])

    def test_concurrent_identical_refreshes(self):
        self.write_claude(NOW, 5)
        rows = usage.read_claude_hook(self.claude, NOW)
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
        self.assertEqual(len(snap["pools"]), 6)
        self.assertTrue(snap["history"])
        self.assertEqual(json.loads(self.run_script("usage.py", "--history").stdout), snap["history"])
        self.assertEqual(self.count_calls(), 1)

    def test_version_two_history_continues_under_all_models(self):
        path = usage.history_path(self.home)
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path)) as db, db:
            db.execute(usage.CREATE_SAMPLES)
            db.execute("INSERT INTO samples(provider,pool,window,as_of,used_percent) VALUES(?,?,?,?,?)",
                       ("Claude", "Claude", "weekly", usage.utc_iso(NOW - 1800), 80))
        self.install_claude_command()
        snap = self.poll(full=True)
        self.assertEqual(snap["pools"][0]["burn_rate_pph"], 14)
        self.assertEqual([s["pool"] for s in snap["history"]], ["All models", "Fable", "Other family"])
        self.assertEqual([len(s["samples"]) for s in self.poll(full=True)["history"]], [2, 1, 1])

    def test_preview_fixture_rates_match_history(self):
        tz = patch.dict(os.environ, TZ="America/Toronto")
        tz.start()
        time.tzset()
        self.addCleanup(time.tzset)
        self.addCleanup(tz.stop)
        expected = {"ordinary-day": [], "bad-day": ["All models", "Fable", "Codex"], "2026-12-03": ["Fable"]}
        for fixture, names in expected.items():
            snap = json.loads((PROJECT / "fixtures" / (fixture + ".json")).read_text())
            now = usage.timestamp(snap["refreshed_at"])
            calculated = []
            for row in snap["pools"]:
                series, = (s for s in snap["history"] if all(s[k] == row[k] for k in usage.ALLOWANCE_KEY))
                copy = dict(row)
                usage.apply_burn(copy, series["samples"], now)
                calculated.append(copy)
            usage.assign_menu_slots(calculated)
            self.assertEqual(calculated, snap["pools"])
            self.assertEqual([r["pool"] for r in calculated if r["at_risk"]], names)
            if fixture == "bad-day":
                warnings = [r for r in calculated if r["at_risk"] and r["runs_out_before_reset"]]
                self.assertEqual(min(warnings, key=lambda r: r["runs_out_in_seconds"])["provider"], "ChatGPT")
            if fixture == "2026-12-03":
                self.assertEqual([r["used_percent"] for r in calculated], [87, 99, 13, 54, 100, 8, 15])
                self.assertEqual(usage.menu_title(calculated),
                                 "Claude All models 87% / Fable 99% ! · ChatGPT 13% · Gemini 100% out")
                self.assertIn("9 h, before Monday", calculated[1]["at_risk_reason"])
