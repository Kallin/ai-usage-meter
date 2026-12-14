"""Expose usage.py as a newline-delimited MCP stdio server."""

import json
import sys

from usage import ALL_MODELS, burn_text, collect_usage, percent_text, provider_name, reset_since_reading

PROTOCOLS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
PROVIDER_PROPERTY = {"type": "string", "description": "Claude, ChatGPT, or Antigravity"}
TOOLS = [
    {
        "name": "ai_usage",
        "description": "Read allowance windows, recent burn rates, reset times and reasons for risk.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "provider": PROVIDER_PROPERTY,
                "refresh": {
                    "type": "boolean",
                    "description": "Bypass the five-minute cache for the selected Claude or Antigravity reports",
                    "default": False,
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "ai_usage_can_start",
        "description": "Check usage bars, availability and risk for each window of a pool.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "provider": PROVIDER_PROPERTY,
                "pool": {"type": "string", "description": "Pool name from ai_usage"},
            },
            "required": ["provider", "pool"],
            "additionalProperties": False,
        },
    },
]


class RPCError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def text_result(*texts, is_error=False):
    result = {"content": [{"type": "text", "text": text} for text in texts]}
    if is_error:
        result["isError"] = True
    return result


def describe(row):
    return (f"{row['provider']} / {row['pool']} ({row['window']}, "
            f"{percent_text(row['used_percent'])} used, {burn_text(row)})")


def usage_summary(rows):
    limits = "\n".join(
        f"{state.title()}: " + ("; ".join(describe(row) for row in rows if row["state"] == state)
                              or "none")
        for state in ("out", "low")
    )
    risks = [f"{r['provider']} / {r['pool']} ({r['window']}) · {r['at_risk_reason']}"
             for r in rows if r["at_risk"]]
    return limits + ("\nAt risk: " + "; ".join(risks) if risks else "")


def can_start(rows, pool):
    matching = [row for row in rows if row["pool"].casefold() == pool.casefold()]
    if not matching:
        if len(rows) == 1 and rows[0]["state"] == "unknown" and rows[0]["window"] == "unknown":
            return False, rows[0]["note"] or "Provider reading is unavailable"
        available = ", ".join(dict.fromkeys(row["pool"] for row in rows))
        return False, f"Pool {pool!r} is unavailable. Reported pools: {available}"
    blockers, ready = [], []
    for row in matching:
        reason = describe(row)
        if row["note"]:
            reason += f" ({row['note']})"
        # A reading from before a reset describes the old window. ChatGPT is only read again
        # when Codex next runs, so blocking on such a reading would never clear.
        if reset_since_reading(row) or (row["state"] == "ok" and not row["at_risk"]):
            ready.append(reason)
        else:
            label = "at risk" if row["at_risk"] else row["state"]
            blockers.append(f"{label}: {reason}")
    if blockers:
        return False, "; ".join(blockers)
    return True, ("Every reported window is below its usage bar or has reset since it was read: "
                  + "; ".join(ready))


def call_tool(params):
    name = params.get("name")
    if name not in [tool["name"] for tool in TOOLS]:
        raise RPCError(-32602, "Unknown tool")
    args = params.get("arguments", {})
    if not isinstance(args, dict):
        return text_result("arguments must be an object", is_error=True)

    try:
        if name == "ai_usage":
            if args.keys() - {"provider", "refresh"}:
                raise ValueError("ai_usage accepts provider and refresh")
            if "provider" in args and not isinstance(args["provider"], str):
                raise ValueError("provider must be a string")
            refresh = args.get("refresh", False)
            if not isinstance(refresh, bool):
                raise ValueError("refresh must be a boolean")
            rows = collect_usage(provider=args.get("provider"), refresh=refresh)
            return text_result(json.dumps(rows, allow_nan=False), usage_summary(rows))

        if args.keys() != {"provider", "pool"} or not all(isinstance(value, str) for value in args.values()):
            raise ValueError("ai_usage_can_start requires a provider and pool string")
        pool = args["pool"].strip()
        if not pool:
            raise ValueError("pool must be nonempty")
        provider = provider_name(args["provider"])
        rows = collect_usage(provider=provider)
        if provider == "Claude" and pool.casefold() == "claude" and not any(
                row["pool"].casefold() == "claude" for row in rows):
            pool = ALL_MODELS  # Version 2 clients called this pool Claude.
        allowed, reason = can_start(rows, pool)
        result = text_result(f"{'Yes' if allowed else 'No'}. {reason}")
        result["structuredContent"] = {"can_start": allowed, "reason": reason, "windows": [
            row for row in rows if row["pool"].casefold() == pool.casefold()
        ]}
        return result
    except ValueError as error:
        return text_result(str(error), is_error=True)


def dispatch(method, params):
    if method == "initialize":
        version = params.get("protocolVersion")
        return {
            "protocolVersion": version if version in PROTOCOLS else PROTOCOLS[0],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "ai-usage-meter", "version": "4.0.0"},
        }
    if method in ("ping", "notifications/initialized"):
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        return call_tool(params)
    raise RPCError(-32601, "Method not found")


def error_response(id_value, code, message):
    return {"jsonrpc": "2.0", "id": id_value, "error": {"code": code, "message": message}}


def handle_line(line):
    try:
        request = json.loads(line)
    except (ValueError, RecursionError):
        return error_response(None, -32700, "Parse error")

    if (not isinstance(request, dict) or request.get("jsonrpc") != "2.0"
            or not isinstance(request.get("method"), str)):
        return error_response(None, -32600, "Invalid request")
    if "id" not in request:
        # The initialized notification has no server-side work or response.
        return None
    id_value = request["id"]
    if type(id_value) not in (str, int, type(None)):
        return error_response(None, -32600, "Invalid request ID")
    params = request.get("params", {})
    if not isinstance(params, dict):
        return error_response(id_value, -32602, "params must be an object")
    try:
        result = dispatch(request["method"], params)
    except RPCError as error:
        return error_response(id_value, error.code, str(error))
    except Exception as error:
        return error_response(id_value, -32603, f"Internal error: {error}")
    return {"jsonrpc": "2.0", "id": id_value, "result": result}


def main():
    for line in sys.stdin.buffer:
        reply = handle_line(line)
        if reply is not None:
            print(json.dumps(reply, allow_nan=False), flush=True)


if __name__ == "__main__":
    main()
