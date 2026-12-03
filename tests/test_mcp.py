import json

from tests.test_usage import FixtureHome


class MCPTests(FixtureHome):
    def setUp(self):
        super().setUp()
        self.install_claude()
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

    def test_ai_usage_json_and_two_line_summary(self):
        _, reply = self.exchange(self.call(2, "ai_usage"))
        content = reply["result"]["content"]
        self.assertEqual([item["type"] for item in content], ["text", "text"])
        rows = json.loads(content[0]["text"])
        self.assertEqual(len(rows), 7)
        out, low = content[1]["text"].splitlines()
        self.assertTrue(out.startswith("Out: Antigravity / Gemini Models"))
        self.assertIn("five hour", out)
        self.assertTrue(low.startswith("Low: Claude / Claude"))
        self.assertIn("reset", low)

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

    def test_bad_arguments_and_unknown_method(self):
        _, invalid, missing = self.exchange(
            self.call(2, "ai_usage", refresh="true"),
            self.request(3, "unsupported"),
        )
        self.assertTrue(invalid["result"]["isError"])
        self.assertEqual(missing["error"]["code"], -32601)
        self.assertEqual(self.count_calls(), 0)
