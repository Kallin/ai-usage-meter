import json
import time

import usage

from tests.test_usage import FixtureHome


class MCPTests(FixtureHome):
    def setUp(self):
        super().setUp()
        self.install_claude()
        self.install_claude_command()
        self.install_codex()

    def exchange(self, *requests):
        initialize = {
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                       "clientInfo": {"name": "fixture", "version": "1"}},
        }
        initialized = {"jsonrpc": "2.0", "method": "notifications/initialized"}
        lines = "\n".join(json.dumps(request) for request in (initialize, initialized, *requests))
        result = self.run_script("mcp_server.py", input_text=lines + "\n")
        self.assertEqual(result.stderr, "")
        return [json.loads(line) for line in result.stdout.splitlines()]

    def request(self, id_value, method, params=None):
        return {"jsonrpc": "2.0", "id": id_value, "method": method, "params": params or {}}

    def call(self, id_value, name, **arguments):
        return self.request(id_value, "tools/call", {"name": name, "arguments": arguments})

    def test_initialize_list_and_ping(self):
        responses = self.exchange(self.request(2, "tools/list"), self.request(3, "ping"))
        self.assertEqual([response["id"] for response in responses], [1, 2, 3])
        self.assertEqual(responses[0]["result"]["protocolVersion"], "2024-11-05")
        self.assertEqual(responses[0]["result"]["capabilities"], {"tools": {}})
        tools = responses[1]["result"]["tools"]
        self.assertEqual([tool["name"] for tool in tools], ["ai_usage", "ai_usage_can_start"])
        self.assertEqual(responses[2]["result"], {})
        self.assertEqual(self.count_calls(), 0)

    def test_ai_usage_json_and_summary(self):
        _, reply = self.exchange(self.call(2, "ai_usage"))
        content = reply["result"]["content"]
        self.assertEqual([item["type"] for item in content], ["text", "text"])
        rows = json.loads(content[0]["text"])
        self.assertEqual(len(rows), 8)
        out, low, risk = content[1]["text"].splitlines()
        self.assertTrue(out.startswith("Out: Antigravity / Gemini Models"))
        self.assertIn("five hour", out)
        self.assertTrue(low.startswith("Low: Claude / All models"))
        self.assertIn("Claude / Fable (weekly, 99% used", low)
        self.assertIn("reset", low)
        self.assertTrue(risk.startswith("At risk: Claude / Fable"))
        self.assertNotIn("Gemini", risk)
        fable, = (r for r in rows if r["pool"] == "Fable")
        self.assertIn(fable["at_risk_reason"], risk)

    def test_ai_usage_filter_and_refresh(self):
        _, filtered, first, cached, forced = self.exchange(
            self.call(2, "ai_usage", provider="chatgpt", refresh=True),
            self.call(3, "ai_usage", provider="Antigravity"),
            self.call(4, "ai_usage", provider="Antigravity"),
            self.call(5, "ai_usage", provider="Antigravity", refresh=True),
        )
        self.assertEqual({r["provider"] for r in json.loads(filtered["result"]["content"][0]["text"])}, {"ChatGPT"})
        for response in (first, cached, forced):
            self.assertEqual(len(json.loads(response["result"]["content"][0]["text"])), 4)
        self.assertEqual(self.count_calls(), 2)

    def test_claude_family_answers_and_legacy_all_models_name(self):
        _, report, low, ready, legacy = self.exchange(
            self.call(2, "ai_usage", provider="Claude", refresh=True),
            self.call(3, "ai_usage_can_start", provider="Claude", pool="fAbLe"),
            self.call(4, "ai_usage_can_start", provider="Claude", pool="Other family"),
            self.call(5, "ai_usage_can_start", provider="Claude", pool="Claude"),
        )
        rows = json.loads(report["result"]["content"][0]["text"])
        self.assertEqual([(r["pool"], r["window"]) for r in rows],
                         [(name, "weekly") for name in ("All models", "Fable", "Other family")])
        for reply, name, used, allowed in [(low, "Fable", 99, False), (ready, "Other family", 12, True),
                                            (legacy, "All models", 87, False)]:
            decision = reply["result"]["structuredContent"]
            self.assertEqual(decision["can_start"], allowed)
            window, = decision["windows"]
            self.assertEqual((window["pool"], window["used_percent"]), (name, used))
            self.assertIn(name, decision["reason"])
        self.assertEqual(self.count_calls(), 0)

    def test_high_percentage_blocks_even_with_a_higher_configured_low_bar(self):
        self.claude_report.write_text("Current week (Fable): 99% used · resets tomorrow at 12pm (America/Toronto)")
        config = self.home / ".config/ai-usage-meter/config.json"
        config.parent.mkdir(parents=True)
        config.write_text('{"bars":{"Claude":{"Fable":{"weekly":100}}}}')
        _, reply = self.exchange(self.call(2, "ai_usage_can_start", provider="Claude", pool="Fable"))
        decision = reply["result"]["structuredContent"]
        row, = decision["windows"]
        self.assertEqual(row["state"], "ok")
        self.assertTrue(row["at_risk"])
        self.assertFalse(decision["can_start"])
        self.assertIn(row["at_risk_reason"], decision["reason"])
        self.assertIn("too little history", decision["reason"])

    def test_can_start_yes_no_and_unknown_pool(self):
        _, yes, no, missing = self.exchange(
            self.call(2, "ai_usage_can_start", provider="ChatGPT", pool="codex"),
            self.call(3, "ai_usage_can_start", provider="Antigravity", pool="Gemini Models"),
            self.call(4, "ai_usage_can_start", provider="Claude", pool="missing"),
        )
        self.assertTrue(yes["result"]["structuredContent"]["can_start"])
        self.assertFalse(no["result"]["structuredContent"]["can_start"])
        self.assertIn("out", no["result"]["structuredContent"]["reason"])
        self.assertFalse(missing["result"]["structuredContent"]["can_start"])
        self.assertIn("unavailable", missing["result"]["structuredContent"]["reason"])

    def test_reading_from_before_a_passed_reset_does_not_block(self):
        now = int(time.time())
        limits = {"limit_id": "codex", "rate_limit_reached_type": "weekly",
                  "primary": {"used_percent": 100, "window_minutes": 10080, "resets_at": now - 3600}}
        self.install_codex(mtime=now - 3 * 86400, contents=json.dumps({"rate_limits": limits}))
        _, start = self.exchange(self.call(2, "ai_usage_can_start", provider="ChatGPT", pool="Codex"))
        decision = start["result"]["structuredContent"]
        self.assertTrue(decision["can_start"])
        self.assertIn("reset since last reading", decision["reason"])
        self.assertEqual(decision["windows"][0]["state"], "out")
        # The same exhausted reading still blocks while its reset lies ahead.
        limits["primary"]["resets_at"] = now + 3600
        self.install_codex(mtime=now - 60, contents=json.dumps({"rate_limits": limits}))
        _, start = self.exchange(self.call(2, "ai_usage_can_start", provider="ChatGPT", pool="Codex"))
        self.assertFalse(start["result"]["structuredContent"]["can_start"])

    def test_bad_arguments_and_unknown_method(self):
        _, invalid, missing = self.exchange(
            self.call(2, "ai_usage", refresh="true"),
            self.request(3, "unsupported"),
        )
        self.assertTrue(invalid["result"]["isError"])
        self.assertEqual(missing["error"]["code"], -32601)
        self.assertEqual(self.count_calls(), 0)

    def test_unexpected_exception_returns_internal_error(self):
        import mcp_server
        from unittest.mock import patch

        with patch.object(mcp_server, "dispatch", side_effect=RuntimeError("boom")):
            reply = mcp_server.handle_line(b'{"jsonrpc":"2.0","id":9,"method":"ping"}')
        self.assertEqual(reply["id"], 9)
        self.assertEqual(reply["error"]["code"], -32603)
        self.assertIn("boom", reply["error"]["message"])

    def test_both_tools_report_before_reset_risk_below_usage_bar(self):
        now = int(time.time())
        old = usage.pool_row("ChatGPT", "Codex", "five hour", now, used=40, as_of=now - 1800)
        usage.record_history(self.home, [old], now, False, "ChatGPT")
        limits = {"limit_id": "codex", "primary": {"used_percent": 70, "window_minutes": 300,
                                                     "resets_at": now + 9000}}
        self.install_codex(mtime=now, contents=json.dumps({"rate_limits": limits}))
        _, summary, start = self.exchange(
            self.call(2, "ai_usage", provider="ChatGPT"),
            self.call(3, "ai_usage_can_start", provider="ChatGPT", pool="Codex"),
        )
        row, = json.loads(summary["result"]["content"][0]["text"])
        self.assertEqual((row["state"], row["burn_rate_pph"]), ("ok", 60))
        self.assertAlmostEqual(row["runs_out_in_seconds"], 1800, delta=5)
        self.assertIs(row["runs_out_before_reset"], True)
        self.assertTrue(row["at_risk"])
        self.assertEqual(row["projection_window_hours"], 1)
        self.assertIn(row["at_risk_reason"], summary["result"]["content"][1]["text"])
        self.assertIn("At risk: ChatGPT / Codex", summary["result"]["content"][1]["text"])
        decision = start["result"]["structuredContent"]
        self.assertFalse(decision["can_start"])
        self.assertIn("before ", decision["reason"])
        self.assertIn("60.00 points per hour", decision["reason"])
        self.assertEqual(decision["windows"][0]["burn_rate_pph"], 60)
        self.assertTrue(decision["windows"][0]["runs_out_before_reset"])
