# AI Usage Meter

See how much of each AI allowance you’ve used, how fast it’s going, and whether it will last until reset. The macOS menu-bar app, CLI and MCP server share the same local history and Python calculation.

<img src="docs/ordinary-day/menubar-dark.png" width="195" alt="Ordinary-day menu bar with provider gauges and recent burn indicators">

<img src="docs/ordinary-day/popover-light.png" width="510" alt="Ordinary-day popover with each allowance, reset countdown and 24-hour chart">

The bad-day fixture includes an exhausted allowance, a window projected to run out in 37 minutes, and a missing reading. [Bad-day popover](docs/bad-day/popover-dark.png) · [Ordinary-day dark popover](docs/ordinary-day/popover-dark.png) · [Ordinary-day light capsule](docs/ordinary-day/menubar-light.png)

## Providers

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
/usr/bin/python3 -B usage.py --history
/usr/bin/python3 -B usage.py --snapshot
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

## History and burn rate

Every poll from the app, CLI or MCP records new readings in `~/Library/Application Support/ai-usage-meter/history.sqlite3`. The meter keeps 14 days by source timestamp. A transaction deduplicates concurrent polls of the same provider, pool and window. A changed percentage at the same timestamp is kept as a correction. A changed timestamp with the same percentage records a period of steady usage. A failed poll with no source timestamp adds no sample.

- `--json` prints the current pools. Each includes `burn_rate_pph` in percentage points per hour, `burn_status`, `runs_out_in_seconds` from the refresh time and `runs_out_before_reset`.
- `--history` exports the retained series without polling any provider. Each series has a `provider`, `pool`, `window` and chronological `samples` with `as_of`, `used_percent` and `segment`. A percentage drop starts a new segment. A missing percentage breaks the trace.
- `--snapshot` polls once and returns `refreshed_at`, `pools` and `history` together. This is also the preview fixture format.

The rate is the change between the oldest and newest usable readings in the past hour, within the current segment. It requires at least five minutes of observations and a latest reading at most 15 minutes old. The status is `measured`, `insufficient_data`, `stale` or `unknown`. A measured zero means usage held steady. Missing rates and projections are JSON `null`.

For a positive rate, the meter projects the time to reach 100% from the latest reading and compares that time with the provider’s reset. A window already out has zero time left. An unknown reset leaves the comparison unknown. The estimate assumes usage continues at the measured rate.

## macOS menu bar

Build with the macOS Command Line Tools on macOS 13 or newer. Swift Charts and SwiftUI are system frameworks.

```sh
./build.sh
open "build/AI Usage Meter.app"
```

The capsule shows each provider’s most-used allowance, giving priority to a provider-reported exhausted window. Rings, numbers, bars and chart traces use green below 50% used, yellow from 50%, orange from 75%, red from 90%, and grey for unknown readings. A runtime lookup in `/Applications` and `~/Applications` supplies the installed app’s icon, with Codex as a fallback for ChatGPT. A missing app gets a drawn initial.

The small ascending bars beside a number indicate the fastest recent burn among that provider’s available windows. One bar means a positive rate below 3 pp/h, two mean 3 to under 10 pp/h, and three mean at least 10 pp/h. **Compact menu bar** saves the preference and shows just the icons and rings.

Click the capsule for every allowance’s percentage, reset countdown, reading age, rate and projected exhaustion. A warning symbol and “before reset” identify the windows projected to run out early. Each chart covers the selected 24 hours or 7 days on a fixed 0–100% scale. A vertical drop marks an observed reset. The header stays visible while the cards scroll. Its buttons refresh immediately, copy the readings and forecasts as text, or quit. Automatic polls run every five minutes.

### Render previews offline

From the repo directory, run the built binary directly. No login, provider calls, installed icons or screen capture are needed. The renderer uses fixture time and monograms, and expands the cards so the entire popover can be inspected.

```sh
binary="build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter"
"$binary" --render-preview docs/ordinary-day --fixture fixtures/ordinary-day.json
"$binary" --render-preview docs/bad-day --fixture fixtures/bad-day.json
```

Each directory gets `menubar-light.png`, `menubar-dark.png`, `popover-light.png` and `popover-dark.png` at 2× scale.

### Upgrade an existing login installation

Build first, then stop the running copy before replacing the bundle. For the existing LaunchAgent installation, from the repo directory run

```sh
./build.sh
launchctl bootout "gui/$(id -u)/local.ai-usage-meter"
ditto "build/AI Usage Meter.app" "$HOME/Applications/AI Usage Meter.app"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
```

For a manually launched copy, choose **Quit**, replace the bundle with the same `ditto` command, then open the installed app. History begins on the first version 2 poll. Restart existing MCP stdio sessions so they load the updated Python code. The existing plist and MCP registrations work at the same paths.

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

- `ai_usage` returns the current JSON rows and summarizes out, low and projected-before-reset windows. The optional `provider` filter polls just that provider. Set `refresh: true` to bypass the Antigravity cache when it is included.
- `ai_usage_can_start` takes a case-insensitive `provider` and `pool`. It answers no when a window is out, low, unknown or projected to run out before reset, or when the pool is missing. An unavailable rate alone leaves the version 1 decision intact. The answer includes the reason and all matching rows in `structuredContent.windows`.

## Offline tests

```sh
python3 -m unittest
/usr/bin/python3 -B -m unittest
```

The tests use fixture usage files and a fake Antigravity executable. They exercise the CLI, history retention and deduplication, rates across resets and gaps, fixture forecasts, and both MCP tools over stdio.
