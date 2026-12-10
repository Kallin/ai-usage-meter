# AI Usage Meter

See how much of each AI allowance you’ve used, how fast it’s going, and whether it will last until reset. The macOS menu-bar app, CLI and MCP server share the same local history and Python calculation.

<img src="docs/2026-12-03/menubar-dark.png" width="253" alt="Claude all models 87%, Fable 99% with a warning triangle, ChatGPT 13%, and Gemini 100% with a cross">

<img src="docs/2026-12-03/popover-light.png" width="900" alt="Claude card first, with Fable projected to run out in about nine hours before Monday’s reset">

The December 3 fixture uses the supplied percentages with illustrative history. Its Fable reading held steady in the last hour, but the longer trend projects exhaustion in about nine hours. Gemini's five-hour allowance is already out. The bad-day example puts ChatGPT first, and the ordinary day has no risk banner. [December 3 compact capsule](docs/2026-12-03/menubar-compact-dark.png) · [Bad-day popover](docs/bad-day/popover-dark.png) · [Ordinary-day popover](docs/ordinary-day/popover-light.png)

## Providers

| Provider | Pools | Local source |
| --- | --- | --- |
| Claude | All models, each reported model family, and a five-hour window when available | `claude -p "/usage" --output-format text`, with `~/.claude/usage-meter.json` from the hook as fallback |
| ChatGPT | Codex | The last `rate_limits` object in the newest matching log among the 15 most recently modified session logs |
| Antigravity | Gemini Models, Claude and GPT models | `agy -p /usage --print-timeout 40s` |

Each row reports a window, used and remaining percentages, reset time, and reading time. ChatGPT uses the session log’s modification time and the core parses only the `rate_limits` object. Antigravity reports remaining percentages and the meter converts them to used. A reset at the Unix epoch is displayed as a window that has yet to start.

Claude reports percent used. The meter reads reset times in the report’s time zone. It compares the all-models weekly figure with the hook and shows the hook’s value and timestamp if they differ. The hook can also supply a five-hour reading when the command omits it.

Claude and Antigravity each have a five-minute cache in `~/.cache/ai-usage-meter/`. If a refresh fails, the meter shows the last good report with its age. If Claude has no cached report, it uses the hook. Both commands run in `/` with stdin from `/dev/null`. Claude has a 30-second timeout. For offline tests, set `AI_USAGE_METER_CLAUDE_COMMAND` or `AI_USAGE_METER_AGY_COMMAND` to an executable that accepts the corresponding arguments. Live Antigravity readings require a signed-in CLI and network access.

The meter marks a window low at 80% used and out at 100% used or when the provider reports a reached limit. Missing readings show an explanation.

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
      "All models": {
        "weekly": 88
      }
    }
  }
}
```

## History and burn rate

Every poll from the app, CLI or MCP records new readings in `~/Library/Application Support/ai-usage-meter/history.sqlite3`. The meter keeps 14 days by source timestamp. A transaction deduplicates concurrent polls of the same provider, pool and window. A changed percentage at the same timestamp is kept as a correction. A changed timestamp with the same percentage records a period of steady usage. A failed poll with no source timestamp adds no sample.

- `--json` prints each window’s `at_risk` boolean and human-readable `at_risk_reason`, including the reported reset in local time when available. It also includes the last hour’s `burn_rate_pph` and `burn_status`, the forecast’s `projection_rate_pph` and `projection_window_hours`, and its `runs_out_in_seconds` and `runs_out_before_reset`. Rates are percentage points per hour and the countdown starts at refresh time.
- `--history` exports the retained series without polling any provider. Each series has a `provider`, `pool`, `window` and chronological `samples` with `as_of`, `used_percent` and `segment`. A percentage drop starts a new segment. A missing percentage breaks the trace.
- `--snapshot` polls once and returns `refreshed_at`, `pools` and `history` together. This is also the preview fixture format.

**A window is at risk when its projected exhaustion precedes reset, or when it has used at least 90% and is still available.** A reached limit or 100% usage is out. The configurable low bar controls the separate `low` state. A 90% reading with too little history still triggers a warning and carries no estimated exhaustion time.

For a weekly forecast the meter takes the change between the oldest and newest usable readings in the past 24 hours, within the current uninterrupted segment. Those readings must span at least six hours. The meter still reports the last hour’s burn rate when readings span at least five minutes, and uses that rate to forecast five-hour windows. A drop or missing percentage breaks the segment. The latest reading must be at most 15 minutes old and any reported reset must still be ahead.

“Too little history” means there is insufficient coverage to project exhaustion. A measured zero means usage held steady. A positive pace projects forward from the reading time, accounting for reading age before comparing with reset. An unknown reset leaves the comparison unknown. Missing estimates are JSON `null`. The hourly burn status can be `measured`, `insufficient_data`, `stale` or `unknown`.

## macOS menu bar

Build with the macOS Command Line Tools on macOS 13 or newer. Swift Charts and SwiftUI are system frameworks.

```sh
./build.sh
open "build/AI Usage Meter.app"
```

Claude has one icon and two weekly gauges. The all-models week (A) comes first, followed by the model family's initial (F for Fable). Each available gauge has its own percentage. A missing family leaves a single gauge. When several families are reported, the most urgent family takes the second slot. If Claude reports only a session, its gauge appears on its own. A warning beside the Claude icon calls attention to risk in another window when both displayed weeks are clear.

ChatGPT and Antigravity each get one gauge. Selection gives priority to at-risk windows, then exhausted windows, then the highest percentage used. Among at-risk windows the earliest projected exhaustion before reset wins, followed by the highest usage. The Python core assigns `menu_slot` to the displayed rows so the app and `--menubar` show the same selection. A warning triangle marks risk and a circled cross marks an exhausted window. Rings, numbers, bars and chart traces use green below 50% used, yellow from 50%, orange from 75%, red from 90%, and grey for unknown readings.

Icons come from installed apps in `/Applications` and `~/Applications`, with Codex as a fallback for ChatGPT. For Antigravity the meter also checks registered bundle identifiers, nested application folders and the Homebrew cask containing `agy`. A drawn initial appears if no icon is found.

The small ascending bars indicate the provider’s fastest burn over the last hour among available windows. One bar means a positive rate below 3 points per hour, two mean 3 to under 10, and three mean at least 10. **Compact menu bar** hides numbers and burn bars while keeping the gauges and warning marks.

Click the capsule to open a standalone two-column window sized to fit the screen without scrolling (`Esc` or `⌘W` to hide, `⌘R` to refresh), showing every allowance’s percentage, reset countdown, reading age, burn rate, pace and forecast in a structured grid. Providers with an at-risk window move to the top in urgency order, with a warning banner naming the most urgent window. Each chart uses a fixed 0–100% scale and supports **Current period** (from period start through Now to reset, with an even-pace guide and dashed projection line), **24 hours**, or **7 days**. A vertical drop marks an observed reset in history views. The header buttons refresh immediately, copy the readings and forecasts as text, or quit. Automatic polls run every five minutes.

### Render previews offline

From the repo directory, run the built binary directly. No login, provider calls, installed icons or screen capture are needed. The renderer uses fixture time and monograms, and expands the cards so the entire popover can be inspected.

```sh
binary="build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter"
"$binary" --render-preview docs/ordinary-day --fixture fixtures/ordinary-day.json
"$binary" --render-preview docs/bad-day --fixture fixtures/bad-day.json
"$binary" --render-preview docs/2026-12-03 --fixture fixtures/2026-12-03.json
```

Each directory gets six PNGs at 2× scale covering the regular capsule, compact capsule and full popover in light and dark appearances. The checked-in fixtures use Toronto local time.

### Upgrade an existing login installation

Build first, then stop the running copy before replacing the bundle. For the existing LaunchAgent installation, from the repo directory run

```sh
./build.sh
launchctl bootout "gui/$(id -u)/local.ai-usage-meter"
ditto "build/AI Usage Meter.app" "$HOME/Applications/AI Usage Meter.app"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"
```

For a manually launched copy, choose **Quit**, replace the bundle with the same `ditto` command, then open the installed app. The first version 3 poll carries version 2 Claude history forward under “All models.” Existing `Claude` pool thresholds still apply to all models unless overridden. Restart existing MCP stdio sessions so they load the updated Python code. The existing plist and MCP registrations work at the same paths.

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

- `ai_usage` returns the current JSON rows and summarizes out, low and at-risk windows. The optional `provider` filter polls just that provider. Set `refresh: true` to bypass the caches for any included command sources.
- `ai_usage_can_start` takes a case-insensitive `provider` and `pool`. It answers no when a window is out, low, unknown or at risk, or when the pool is missing. An unavailable rate alone leaves the decision intact. The answer includes the reason and all matching rows with their risk assessments in `structuredContent.windows`.

## Offline tests

```sh
python3 -m unittest
/usr/bin/python3 -B -m unittest
```

The tests use fixture usage files and fake Claude and Antigravity executables. They exercise report parsing, cache and hook fallback, gauge selection, history retention and deduplication, weekly and five-hour forecasts across resets and gaps, threshold-only warnings, the preview fixtures, and both MCP tools over stdio.
