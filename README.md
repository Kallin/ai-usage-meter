# AI Usage Meter

See how much of each AI coding allowance you’ve used. The CLI, macOS menu-bar app, and MCP server share the same Python core.

| Provider | Pools | Local source |
| --- | --- | --- |
| Claude | Claude | `~/.claude/usage-meter.json` from the hook |
| ChatGPT | Codex | The last `rate_limits` object in the newest matching log among the 15 most recently modified session logs |
| Antigravity | Gemini Models, Claude and GPT models | `agy -p /usage --print-timeout 40s` |

Each row reports a window, used and remaining percentages, reset time, and reading time. ChatGPT uses the session log’s modification time and the core parses only the `rate_limits` object. Antigravity reports remaining percentages and the meter converts them to used. A reset at the Unix epoch is displayed as a window that has yet to start.

The meter marks a window low at 80% used and out at 100% used or when the provider reports a reached limit. Missing readings show an explanation. Antigravity uses a five-minute cache in `~/.cache/ai-usage-meter/` and shows the last good reading and its age if a refresh fails. Live Antigravity readings require a signed-in CLI and network access. For offline use with a fixture or fake, set `AI_USAGE_METER_AGY_COMMAND` to the path of an executable that accepts the same arguments. The core starts it in `/` with stdin closed to input.

## CLI

Run from this directory with Python 3.9 or newer.

```sh
/usr/bin/python3 -B usage.py
/usr/bin/python3 -B usage.py --json
/usr/bin/python3 -B usage.py --menubar
/usr/bin/python3 -B usage.py --json --refresh
```

For example, to set Claude’s weekly low threshold to 88%, save this in `~/.config/ai-usage-meter/config.json`. Use the provider, pool, and window names from `--json` as the keys.

```json
{
  "bars": {
    "Claude": {
      "Claude": {
        "weekly": 88
      }
    }
  }
}
```

## macOS menu bar

Build with the macOS Command Line Tools. The app runs as a menu-bar accessory, with its Swift module cache in `build/`.

```sh
./build.sh
open "build/AI Usage Meter.app"
```

The title shows the worst reported window for each provider, with its state in color. The Antigravity segment uses the affected pool’s short name, such as Gemini. Open the menu for all windows, their usage bars, reset countdowns, reading ages, and source notes. The app checks every five minutes. **Refresh now** also bypasses the Antigravity cache, and **Copy as text** copies the displayed readings.

### Start at login

Quit the app if you opened it from `build/`. From the repo directory, copy the app and the LaunchAgent template into your user folders, set the executable path, then load the agent.

```sh
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
ditto "build/AI Usage Meter.app" "$HOME/Applications/AI Usage Meter.app"
cp LaunchAgent.plist.template "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
plutil -replace ProgramArguments.0 -string "$HOME/Applications/AI Usage Meter.app/Contents/MacOS/AIUsageMeter" "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
```

### Remove the app

For a login installation, unload the LaunchAgent and remove its plist and app bundle.

```sh
launchctl bootout "gui/$(id -u)/local.ai-usage-meter"
rm "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
rm -r "$HOME/Applications/AI Usage Meter.app"
```

If you ran the app directly from `build/`, choose **Quit** and remove `build/AI Usage Meter.app` from this repo.

## MCP registration

Run the shell commands from this repo directory. Keep the checkout at the registered path.

**Claude Code**

```sh
claude mcp add --scope user --transport stdio ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

**Codex**

Add this block to `~/.codex/config.toml`. If you move the checkout, update the absolute path.

```toml
[mcp_servers.ai_usage]
command = "/usr/bin/python3"
args = ["-B", "/path/to/ai-usage-meter/mcp_server.py"]
```

You can also register the server with the CLI.

```sh
codex mcp add ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

**Antigravity**

```sh
agy mcp add ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

The Antigravity syntax was checked with the installed CLI’s `agy mcp --help` and `agy mcp add --help`.

- `ai_usage` returns JSON text and two summary lines for out and low windows with their reset times. The optional `provider` filter reads just that provider. Set `refresh: true` to bypass the Antigravity cache when it is included.
- `ai_usage_can_start` takes a `provider` and a `pool`. It says yes when every reported window for that pool is below its bar and says no for out, low, unknown, or missing readings. Use the pool names in the table above. Both inputs are case-insensitive.

## Offline tests

```sh
python3 -m unittest
/usr/bin/python3 -B -m unittest
```

The tests use fixture usage files and a fake Antigravity executable. They exercise all three CLI formats and drive the MCP server over stdio.
