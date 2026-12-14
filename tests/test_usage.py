import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import usage

PROJECT = Path(__file__).resolve().parents[1]
FIXTURES = Path(__file__).with_name("fixtures")
NOW = 1796325000
SAMPLE = (FIXTURES / "antigravity.tsv").read_text(encoding="utf-8")
CLAUDE_REPORT = (FIXTURES / "claude-usage.txt").read_text(encoding="utf-8")
FAKE_CLAUDE = """#!/usr/bin/python3
import os
from pathlib import Path
import sys

expected = ["-p", "/usage", "--output-format", "text", "--no-session-persistence"]
if os.environ.get("AI_USAGE_TEST_CLAUDE_LEGACY"):
    if sys.argv[1:] == expected:
        sys.exit(64)
    expected.pop()
if sys.argv[1:] != expected or Path.cwd() != Path("/"):
    sys.exit(81)
if not os.path.samestat(os.fstat(0), os.stat("/dev/null")):
    sys.exit(82)
print(Path(os.environ["AI_USAGE_TEST_CLAUDE_REPORT"]).read_text(encoding="utf-8"), end="")
"""
FAKE_AGY = """#!/usr/bin/python3
import os
from pathlib import Path
import sys

if sys.argv[1:] != ["-p", "/usage", "--print-timeout", "40s"]:
    sys.exit(81)
if Path.cwd() != Path("/") or sys.stdin.read():
    sys.exit(82)
with Path(os.environ["AI_USAGE_TEST_AGY_CALLS"]).open("a") as file:
    file.write("call\\n")
mode = os.environ.get("AI_USAGE_TEST_AGY_MODE", "ok")
if mode == "fail":
    print("private diagnostic")
    sys.exit(7)
if mode == "partial":
    print("Gemini Models\\tWeekly Limit Remaining\\t45%\\t2026-12-08T20:01:36Z")
else:
    print(Path(os.environ["AI_USAGE_TEST_AGY_FIXTURE"]).read_text(encoding="utf-8"), end="")
"""
RUN_WITH_FIXTURE_HOME = """
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

home = Path(sys.argv.pop(1))
script = sys.argv.pop(1)
sys.argv[0] = script
with patch("usage.Path.home", return_value=home):
    runpy.run_path(script, run_name="__main__")
"""


class FixtureHome(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix=".usage-test-", dir=PROJECT)
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.claude = self.home / ".claude/usage-meter.json"
        self.claude_command = self.home / "fake claude"
        self.claude_report = self.home / "usage report"
        env = patch.dict(os.environ, {usage.CLAUDE_COMMAND_ENV: str(self.claude_command),
                                      "AI_USAGE_TEST_CLAUDE_REPORT": str(self.claude_report)})
        env.start()
        self.addCleanup(env.stop)
        self.sessions = self.home / ".codex/sessions"
        self.calls = self.home / "agy-calls"
        self.cache = self.home / ".cache/ai-usage-meter/antigravity.json"
        self.command = self.home / "fake agy"
        self.command.write_text(FAKE_AGY, encoding="utf-8")
        self.command.chmod(0o700)
        self.agy_env = {
            usage.AGY_COMMAND_ENV: str(self.command),
            "AI_USAGE_TEST_AGY_CALLS": str(self.calls),
            "AI_USAGE_TEST_AGY_FIXTURE": str(FIXTURES / "antigravity.tsv"),
            "AI_USAGE_TEST_AGY_MODE": "ok",
        }

    def install_claude(self):
        self.claude.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(FIXTURES / "claude.json", self.claude)

    def install_claude_command(self):
        self.claude_report.write_text(CLAUDE_REPORT, encoding="utf-8")
        self.claude_command.write_text(FAKE_CLAUDE, encoding="utf-8")
        self.claude_command.chmod(0o700)

    def install_codex(self, name="usage", mtime=NOW - 10, contents=None):
        path = self.sessions / "2026/12/03" / (name + ".jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        if contents is None:
            shutil.copyfile(FIXTURES / "codex.jsonl", path)
        else:
            path.write_text(contents, encoding="utf-8")
        os.utime(path, (mtime, mtime))
        return path

    def run_script(self, script, *args, input_text=None):
        return subprocess.run(
            [sys.executable, "-B", "-c", RUN_WITH_FIXTURE_HOME, str(self.home), script, *args],
            cwd=PROJECT, input=input_text, capture_output=True, text=True, check=True, timeout=10,
            env={**os.environ, **self.agy_env},
        )

    def count_calls(self):
        return self.calls.read_text(encoding="utf-8").count("\n") if self.calls.exists() else 0


class ClaudeTests(FixtureHome):
    def test_used_weekly_and_null_five_hour(self):
        self.install_claude()
        weekly, = usage.read_claude_hook(self.claude, NOW)
        self.assertEqual((weekly["used_percent"], weekly["remaining_percent"], weekly["state"]), (85, 15, "low"))
        self.assertEqual(weekly["as_of"], usage.utc_iso(1796324720))
        self.assertEqual(weekly["resets_in_seconds"], 1796662800 - NOW)
        self.assertEqual(weekly["pool"], "All models")

    def test_missing_and_invalid_file(self):
        missing, = usage.collect_usage("Claude", home=self.home)
        self.assertEqual(missing["state"], "unknown")
        self.assertEqual(missing["note"], f"Executable not found: {self.claude_command}")
        self.install_claude()
        self.claude.write_text("{", encoding="utf-8")
        invalid, = usage.collect_usage("Claude", home=self.home)
        self.assertEqual(invalid["state"], "unknown")
        self.assertIn("line 1", invalid["note"])

    def test_invalid_window_does_not_hide_sibling(self):
        self.install_claude()
        self.claude.write_text(json.dumps({"at": NOW, "seven_day": True, "five_hour": 44}), encoding="utf-8")
        weekly, five_hour = usage.read_claude_hook(self.claude, NOW)
        self.assertEqual(weekly["state"], "unknown")
        self.assertIn("percentage", weekly["note"])
        self.assertEqual(five_hour["state"], "ok")

    def test_stale_reading_keeps_its_timestamp(self):
        self.install_claude()
        weekly, = usage.read_claude_hook(self.claude, 1796662900)
        self.assertEqual(weekly["as_of"], usage.utc_iso(1796324720))
        self.assertEqual(weekly["resets_in_seconds"], 0)
        self.assertIn("passed", usage.reset_text(weekly))

    def test_configured_bar_changes_low_threshold(self):
        self.install_claude()
        config = self.home / ".config/ai-usage-meter/config.json"
        config.parent.mkdir(parents=True)
        config.write_text('{"bars":{"Claude":{"Claude":{"weekly":88}}}}', encoding="utf-8")
        weekly, = usage.collect_usage("claude", home=self.home)
        self.assertEqual(weekly["state"], "ok")
        config.write_text('{"bars":{"Claude":{"Claude":{"weekly":85}}}}', encoding="utf-8")
        weekly, = usage.collect_usage("claude", home=self.home)
        self.assertEqual(weekly["state"], "low")

    def test_report_model_families_and_end_of_usage_section(self):
        for heading in ("Usage tips", "Other information"):
            rows = usage.parse_claude(CLAUDE_REPORT.replace("Usage tips", heading), NOW, NOW)
            self.assertEqual([(r["pool"], r["window"], r["used_percent"]) for r in rows], [
                ("All models", "weekly", 87), ("Fable", "weekly", 99), ("Other family", "weekly", 12)])
            self.assertEqual(rows[1]["remaining_percent"], 1)
            self.assertEqual(rows[1]["resets_at"], "2026-12-07T17:00:00Z")
            self.assertEqual(rows[2]["resets_at"], "2026-12-07T19:00:00Z")

    def test_session_and_five_hour_labels(self):
        for label in ("Current session", "Current session (5-hour window)", "Current five-hour window",
                      "Current 5 hour"):
            report = f"{label}: 0% used · resets 1:15am (America/Toronto)\n\n" + CLAUDE_REPORT
            row, *weekly = usage.parse_claude(report, NOW, NOW)
            self.assertEqual(len(weekly), 3)
            self.assertEqual((row["pool"], row["window"], row["used_percent"]), ("All models", "five hour", 0))
            self.assertEqual(row["resets_at"], "2026-12-04T06:15:00Z")

    def test_claude_extra_middle_segments(self):
        report = (
            "Current week (all models): 73% used · day 6 of 7 · resets Dec 14 at 12pm (America/Toronto)\n"
            "Current week (Fable): 81% used · resets Dec 14 at 12pm (America/Toronto)\n"
        )
        rows = usage.parse_claude(report, NOW, NOW)
        self.assertEqual(
            [(r["pool"], r["window"], r["used_percent"], r["resets_at"]) for r in rows],
            [
                ("All models", "weekly", 73.0, "2026-12-14T17:00:00Z"),
                ("Fable", "weekly", 81.0, "2026-12-14T17:00:00Z"),
            ],
        )

    def test_reset_year_and_daylight_saving(self):
        for at, reset, expected in [
            ("2026-12-31T20:00:00Z", "Jan 2 at 12am", "2027-01-02T05:00:00Z"),
            ("2026-07-01T20:00:00Z", "Jul 3 at 12pm", "2026-07-03T16:00:00Z"),
            ("2026-11-01T05:45:00Z", "1:30am", "2026-11-01T06:30:00Z"),
        ]:
            stamp = usage.timestamp(at)
            line = f"Current week (Fable): 23.5% used · resets {reset} (America/Toronto)"
            row, = usage.parse_claude(line, stamp, stamp + 366 * 86400)
            self.assertEqual(row["resets_at"], expected)
            self.assertEqual(row["as_of"], at)

    def test_missing_command_uses_hook(self):
        self.install_claude()
        row, = usage.collect_usage("Claude", home=self.home)
        self.assertEqual(row["used_percent"], 85)
        self.assertIn("Hook fallback", row["note"])
        self.assertIn("Executable not found", row["note"])

    def test_hook_cross_check_and_supplemental_session(self):
        self.install_claude_command()
        self.install_claude()
        hook = json.loads(self.claude.read_text())
        hook["five_hour"] = 0
        self.claude.write_text(json.dumps(hook))
        weekly, family, other, session = usage.collect_usage("Claude", home=self.home)
        self.assertEqual(weekly["used_percent"], 87)
        self.assertIn("85%", weekly["note"])
        self.assertIn(usage.utc_iso(hook["at"]), weekly["note"])
        self.assertIsNone(family["note"])
        self.assertEqual((session["window"], session["used_percent"], session["as_of"]),
                         ("five hour", 0, usage.utc_iso(hook["at"])))
        report = "Current session: 8% used · resets 4pm (America/Toronto)\n" + CLAUDE_REPORT
        self.claude_report.write_text(report)
        rows = usage.collect_usage("Claude", refresh=True, home=self.home)
        self.assertEqual([r["used_percent"] for r in rows if r["window"] == "five hour"], [8])

    def test_cache_expiry_force_refresh_and_command_disappearance(self):
        self.install_claude_command()
        with patch.object(usage.time, "time", return_value=NOW) as clock:
            first = usage.collect_usage("Claude", home=self.home)
            self.claude_report.write_text(CLAUDE_REPORT.replace("99%", "98%"))
            clock.return_value = NOW + 299
            self.assertEqual(usage.collect_usage("Claude", home=self.home)[1]["used_percent"], 99)
            clock.return_value = NOW + 300
            updated = usage.collect_usage("Claude", home=self.home)
            self.assertEqual(updated[1]["used_percent"], 98)
            self.assertNotEqual(first[1]["as_of"], updated[1]["as_of"])
            self.claude_report.write_text(CLAUDE_REPORT.replace("99%", "97%"))
            self.assertEqual(usage.collect_usage("Claude", refresh=True, home=self.home)[1]["used_percent"], 97)
            self.claude_command.unlink()
            clock.return_value = NOW + 1200
            cached = usage.collect_usage("Claude", home=self.home)
            self.assertEqual([r["used_percent"] for r in cached], [87, 97, 12])
            for row in cached:
                self.assertEqual(row["as_of"], usage.utc_iso(NOW + 300))
                self.assertIn("15 min old", row["note"])

    def test_invalid_report_keeps_good_family_readings(self):
        self.install_claude_command()
        usage.collect_usage("Claude", home=self.home)
        for bad in ("Usage tips\n" + CLAUDE_REPORT, CLAUDE_REPORT.replace("99%", "101%"),
                    CLAUDE_REPORT.replace("(Fable):", "(Fable)"), CLAUDE_REPORT.replace("99% used", "unknown"),
                    CLAUDE_REPORT.replace("Asia/Kolkata", "Nonesuch")):
            self.claude_report.write_text(bad)
            rows = usage.collect_usage("Claude", refresh=True, home=self.home)
            self.assertEqual(len(rows), 3)
            self.assertIn("Refresh failed", rows[1]["note"])

    def test_command_timeout(self):
        self.install_claude_command()
        with patch.object(usage.subprocess, "run", side_effect=subprocess.TimeoutExpired("claude", 30)) as run:
            row, = usage.collect_usage("Claude", home=self.home)
        self.assertEqual(run.call_args.kwargs["timeout"], 30)
        self.assertIn("timed out after 30 seconds", row["note"])

    def test_failed_command_without_hook_is_not_reported_as_a_missing_file(self):
        # The app hides a provider whose only note says a file or executable is missing.
        self.claude_command.write_text("#!/bin/sh\nexit 3\n", encoding="utf-8")
        self.claude_command.chmod(0o700)
        row, = usage.collect_usage("Claude", home=self.home)
        self.assertEqual((row["state"], row["note"]), ("unknown", "Command exited with status 3"))

    def test_release_without_the_session_flag(self):
        self.install_claude_command()
        with patch.dict(os.environ, {"AI_USAGE_TEST_CLAUDE_LEGACY": "1"}):
            rows = usage.collect_usage("Claude", home=self.home)
        self.assertEqual([(r["used_percent"], r["note"]) for r in rows], [(87, None), (99, None), (12, None)])

    def test_command_finds_helpers_in_the_fallback_directories(self):
        helper = self.home / ".local/bin/usage-test-helper"
        helper.parent.mkdir(parents=True)
        helper.write_text('#!/bin/sh\ncat "$AI_USAGE_TEST_CLAUDE_REPORT"\n', encoding="utf-8")
        helper.chmod(0o700)
        self.claude_report.write_text(CLAUDE_REPORT, encoding="utf-8")
        self.claude_command.write_text("#!/bin/sh\nexec usage-test-helper\n", encoding="utf-8")
        self.claude_command.chmod(0o700)
        with patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}):
            rows = usage.collect_usage("Claude", home=self.home)
        self.assertEqual([r["used_percent"] for r in rows], [87, 99, 12])


class CodexTests(FixtureHome):
    def test_newest_matching_log_and_last_object(self):
        self.install_codex("older", NOW - 30, '{"rate_limits":{"primary":{"used_percent":87}}}')
        self.install_codex("matching", NOW - 20)
        self.install_codex("newest", NOW - 10, '{"rate_limits":null}\n')
        weekly, = usage.read_codex(self.sessions, NOW)
        self.assertEqual((weekly["provider"], weekly["pool"], weekly["window"]), ("ChatGPT", "Codex", "weekly"))
        self.assertEqual(weekly["used_percent"], 11)
        self.assertEqual(weekly["as_of"], usage.utc_iso(NOW - 20))

    def test_marker_across_blocks_and_only_target_decoded(self):
        real = {"primary": {"used_percent": 11}, "extra": {"string": 'quotes " and braces } {'}}
        record = '{"padding":"test", "rate_limits"   : ' + json.dumps(real) + '}\n'
        decoy = json.dumps({"text": 'a fake key "rate_limits": {"private": "do not decode"}'}) + '\n'
        distance = len(record + decoy) - record.index('"rate_limits"')
        log = self.install_codex(contents=record + decoy + " " * ((4 - distance) % 17))
        with patch.object(usage, "SCAN_BLOCK", 17), patch.object(usage.json, "loads", wraps=json.loads) as load:
            self.assertEqual(usage.last_rate_limits(log), real)
        load.assert_called_once()
        self.assertEqual(json.loads(load.call_args.args[0]), real)

    def test_fifteen_log_scan_limit(self):
        self.install_codex("too_old", NOW - 16)
        for index in range(15):
            self.install_codex(str(index), NOW - index, '{"rate_limits":null}')
        with patch.object(usage, "last_rate_limits", wraps=usage.last_rate_limits) as scan:
            row, = usage.collect_usage("ChatGPT", home=self.home)
        self.assertEqual(scan.call_count, 15)
        self.assertEqual(row["state"], "unknown")
        self.assertIn("newest 15", row["note"])

    def test_provider_reached_overrides_percent(self):
        self.install_codex(contents=json.dumps({"rate_limits": {
            "primary": {"used_percent": 70, "window_minutes": 300, "resets_at": NOW + 600},
            "secondary": None, "rate_limit_reached_type": "codex",
        }}))
        row, = usage.read_codex(self.sessions, NOW)
        self.assertEqual((row["window"], row["state"], row["used_percent"]), ("five hour", "out", 70))
        self.assertIn("reached", row["note"])

    def test_missing_sessions_source(self):
        row, = usage.collect_usage("ChatGPT", home=self.home)
        self.assertEqual(row["state"], "unknown")
        self.assertIn("sessions", row["note"])

    def test_missing_and_invalid_window_fields(self):
        self.install_codex(contents=json.dumps({"rate_limits": {
            "primary": {"window_minutes": 300, "used_percent": None},
            "secondary": {"window_minutes": 120, "used_percent": "bad"},
        }}))
        primary, secondary = usage.read_codex(self.sessions, NOW)
        self.assertEqual((primary["state"], secondary["state"]), ("unknown", "unknown"))
        self.assertIn("null", primary["note"])
        self.assertIn("percentage", secondary["note"])


class AntigravityTests(FixtureHome):
    def test_remaining_converted_and_utc_reset(self):
        rows = usage.parse_antigravity(SAMPLE, NOW, NOW)
        self.assertEqual([row["used_percent"] for row in rows], [55, 100, 8, 15])
        self.assertEqual([row["state"] for row in rows], ["ok", "out", "ok", "ok"])
        self.assertEqual(rows[0]["resets_at"], "2026-12-08T20:01:36Z")

    def test_not_started_has_no_reset(self):
        sample = SAMPLE.replace("45%\t2026-12-08T20:01:36Z", "100%\t1970-01-01T00:00:00Z")
        row = usage.parse_antigravity(sample, NOW, NOW)[0]
        self.assertEqual((row["used_percent"], row["state"]), (0, "ok"))
        self.assertIsNone(row["resets_at"])
        self.assertIsNone(row["resets_in_seconds"])
        self.assertIn("not started", row["note"])

    def test_missing_and_invalid_usage_rows(self):
        with self.assertRaisesRegex(ValueError, "usage row is missing"):
            usage.parse_antigravity(SAMPLE.rsplit("\n", 2)[0], NOW, NOW)
        with self.assertRaisesRegex(ValueError, "invalid usage percentage or reset time"):
            usage.parse_antigravity(SAMPLE.replace("45%", "101%"), NOW, NOW)

    def test_fake_command_and_five_minute_cache(self):
        with patch.dict(os.environ, self.agy_env), patch.object(usage.time, "time", return_value=NOW) as clock:
            initial = usage.collect_usage("Antigravity", home=self.home)
            self.assertEqual(initial[0]["used_percent"], 55)
            self.assertEqual(self.count_calls(), 1)
            self.assertTrue(self.cache.exists())
            clock.return_value = NOW + 299
            cached = usage.collect_usage("Antigravity", home=self.home)
            self.assertEqual(cached[0]["as_of"], initial[0]["as_of"])
            self.assertEqual(self.count_calls(), 1)
            clock.return_value = NOW + 300
            updated = usage.collect_usage("Antigravity", home=self.home)
            self.assertEqual(self.count_calls(), 2)
            self.assertEqual(updated[0]["as_of"], usage.utc_iso(NOW + 300))

    def test_forced_refresh_and_stale_failure(self):
        with patch.dict(os.environ, self.agy_env), patch.object(usage.time, "time", return_value=NOW) as clock:
            initial = usage.collect_usage("Antigravity", home=self.home)
            clock.return_value = NOW + 10
            usage.collect_usage("Antigravity", refresh=True, home=self.home)
            self.assertEqual(self.count_calls(), 2)
            last_good = self.cache.read_bytes()
            clock.return_value = NOW + 910
            with patch.dict(os.environ, {"AI_USAGE_TEST_AGY_MODE": "fail"}):
                stale = usage.collect_usage("Antigravity", home=self.home)
            self.assertEqual(self.count_calls(), 3)
            self.assertEqual(self.cache.read_bytes(), last_good)
            self.assertEqual(stale[1]["state"], "out")
            self.assertEqual(stale[1]["used_percent"], initial[1]["used_percent"])
            self.assertEqual(stale[1]["as_of"], usage.utc_iso(NOW + 10))
            self.assertIn("status 7", stale[1]["note"])
            self.assertIn("15 min old", stale[1]["note"])
            self.assertNotIn("private diagnostic", stale[1]["note"])

    def test_failed_command_without_cache(self):
        with patch.dict(os.environ, {**self.agy_env, "AI_USAGE_TEST_AGY_MODE": "fail"}):
            row, = usage.collect_usage("Antigravity", home=self.home)
        self.assertEqual(row["state"], "unknown")
        self.assertIn("status 7", row["note"])
        self.assertFalse(self.cache.exists())

    def test_partial_command_output_cannot_replace_last_good(self):
        with patch.dict(os.environ, self.agy_env):
            usage.collect_usage("Antigravity", home=self.home)
            cached = self.cache.read_bytes()
            with patch.dict(os.environ, {"AI_USAGE_TEST_AGY_MODE": "partial"}):
                stale = usage.collect_usage("Antigravity", refresh=True, home=self.home)
        self.assertEqual(len(stale), 4)
        self.assertIn("usage row is missing", stale[0]["note"])
        self.assertEqual(self.cache.read_bytes(), cached)

    def test_timeout_note(self):
        with patch.object(usage, "run_antigravity", side_effect=subprocess.TimeoutExpired("agy", 45)):
            row, = usage.collect_usage("Antigravity", home=self.home)
        self.assertEqual(row["state"], "unknown")
        self.assertIn("timed out after 45 seconds", row["note"])


class EntrypointTests(FixtureHome):
    def test_menu_selection_for_multiple_families_and_a_hidden_session(self):
        report = (CLAUDE_REPORT.replace("99% used", "81% used").replace("12% used", "92% used")
                  .replace("Usage tips", "Current session: 97% used · resets tomorrow at 2pm (America/Toronto)\nUsage tips"))
        self.install_claude_command()
        self.claude_report.write_text(report)
        with patch.object(usage.time, "time", return_value=NOW):
            rows = usage.collect_usage("Claude", home=self.home)
            self.assertEqual(usage.menu_title(rows), "Claude All models 87% / Other family 92% !")
            self.assertEqual(sum(r["menu_slot"] is not None for r in rows), 2)
            self.claude_report.write_text(report.replace("92% used", "22% used"))
            rows = usage.collect_usage("Claude", refresh=True, home=self.home)
            self.assertEqual(usage.menu_title(rows), "Claude All models 87% / Fable 81% / All models (five hour) !")

    def test_single_gauge_shows_at_risk_then_out_then_highest_used(self):
        rows = usage.parse_antigravity(SAMPLE.replace("92%", "9%"), NOW, NOW)
        for row in rows:
            usage.apply_burn(row, [], NOW)
        usage.assign_menu_slots(rows)
        self.assertEqual(usage.menu_title(rows), "Claude/GPT 91% !")
        usage.assign_menu_slots(rows[:2])
        self.assertEqual(usage.menu_title(rows[:2]), "Gemini 100% out")
        rows = usage.parse_antigravity(SAMPLE.replace("0%\t", "30%\t"), NOW, NOW)
        for row in rows:
            usage.apply_burn(row, [], NOW)
        usage.assign_menu_slots(rows)
        self.assertEqual(usage.menu_title(rows), "Gemini 70%")

    def test_cli_json_table_and_title(self):
        self.install_claude()
        self.install_claude_command()
        self.install_codex()
        data = json.loads(self.run_script("usage.py", "--json").stdout)
        self.assertEqual(len(data), 8)
        self.assertEqual(set(data[0]), {
            "provider", "pool", "window", "used_percent", "remaining_percent",
            "resets_at", "resets_in_seconds", "as_of", "state", "note",
            "burn_rate_pph", "burn_status", "runs_out_in_seconds", "runs_out_before_reset",
            "projection_rate_pph", "projection_window_hours", "at_risk", "at_risk_reason", "menu_slot",
        })
        title = self.run_script("usage.py", "--menubar").stdout
        self.assertEqual(title, "Claude All models 87% / Fable 99% ! · ChatGPT 11% · Gemini 100% out\n")
        table = self.run_script("usage.py").stdout.splitlines()
        self.assertEqual(len(table), 9)
        self.assertIn("Provider", table[0])
        self.assertIn("Reset", table[0])
        self.assertIn("At risk · 99% used", "\n".join(table))
        self.assertIn("Claude and GPT models", table[-1])
        self.assertEqual(self.count_calls(), 1)

    def test_unavailable_sources_do_not_hide_others(self):
        self.install_claude()
        with patch.dict(os.environ, {usage.AGY_COMMAND_ENV: str(self.home / "missing-agy")}):
            rows = usage.collect_usage(home=self.home)
        self.assertEqual([row["state"] for row in rows], ["low", "unknown", "unknown"])
        self.assertIn("Executable not found", rows[-1]["note"])

    def test_configured_providers_filters_collection(self):
        self.install_claude()
        self.install_codex()
        config = self.home / ".config/ai-usage-meter/config.json"
        config.parent.mkdir(parents=True)
        config.write_text('{"providers":["claude","chatgpt"]}', encoding="utf-8")
        rows = usage.collect_usage(home=self.home)
        self.assertEqual({row["provider"] for row in rows}, {"Claude", "ChatGPT"})
