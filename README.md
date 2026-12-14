# AI Usage Meter

[![CI](https://github.com/Kallin/ai-usage-meter/actions/workflows/ci.yml/badge.svg)](https://github.com/Kallin/ai-usage-meter/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black.svg)](#quick-install-macos-13)

A native macOS menu-bar app, CLI, and MCP server for tracking AI coding subscription quotas across **Claude**, **ChatGPT (Codex)**, and **Antigravity**. It shows how much you’ve used, how fast you’re burning through it, and whether it will last until reset.

<p align="center">
  <img src="docs/2026-12-03/menubar-dark.png" width="340" alt="Menu bar capsule showing Claude, ChatGPT, and Antigravity usage rings with reset countdowns">
</p>

<p align="center">
  <img src="docs/2026-12-03/popover-light.png" width="900" alt="Two-column AI Usage Meter window showing current-period usage curves, even-pace guides, projected exhaustion, and burn rates">
</p>

<p align="center">
  <a href="docs/bad-day/popover-dark.png">Dark mode (bad day)</a> ·
  <a href="docs/ordinary-day/popover-light.png">Light mode (ordinary day)</a> ·
  <a href="docs/2026-12-03/menubar-compact-dark.png">Compact menu bar</a>
</p>

## Why

If you bounce between Claude Code, Codex, and Antigravity, every provider hides its 5-hour and weekly limits in a different place, and percentage used alone doesn’t tell you whether you’re on track to hit the wall before reset.

AI Usage Meter polls your local CLI/session sources into one lightweight SQLite history and surfaces everything at a glance:

- **Works with any subset of providers:** use 1, 2, or all 3; uninstalled providers are hidden automatically.
- **Current-period trend charts:** plots each allowance from `Start → Now → Reset` against an even-pace budget diagonal, with a dashed depletion forecast and interactive hover scrubbing (plus `24 hours` and `7 days` history views).
- **Zero-scroll floating window + compact menu bar:** single-click the menu bar capsule or press `⌃⌥⇧U` from anywhere (`Esc` / `⌘W` to hide, `⌘R` to refresh).
- **Burn rate & risk forecasting:** warns when your current pace will exhaust a limit before reset, clears stale alarms automatically once a reset window passes, and offers optional native macOS notifications on state transitions.
- **Built-in MCP server:** lets your AI agents check remaining headroom (`ai_usage` / `ai_usage_can_start`) before launching long-running tasks.
- **100% local, zero third-party dependencies:** pure Swift/SwiftUI + Swift Charts + stdlib Python 3. Reads only local CLI output and session logs; sends no telemetry anywhere.

## Quick install (macOS 13+)

Requires Xcode Command Line Tools (`xcode-select --install`) and `/usr/bin/python3` (Python 3.9+). Because it compiles locally on your Mac, there are no Gatekeeper warnings.

```sh
git clone https://github.com/Kallin/ai-usage-meter.git
cd ai-usage-meter
./install.sh
```

`install.sh` compiles `AI Usage Meter.app`, installs it into `~/Applications`, registers a LaunchAgent so it starts at login, and launches it immediately.

- **Try without start-at-login:** `./install.sh --no-login`
- **Upgrade later:** `git pull && ./install.sh`
- **Uninstall:** `./uninstall.sh` (add `--purge` to also remove local history, cache, config, and preferences)

## Supported providers

| Provider | Tracked windows | Local source |
| --- | --- | --- |
| **Claude** | All models, each reported model family, and 5-hour session when available | `claude -p "/usage" --output-format text --no-session-persistence` (with optional fallback to `~/.claude/usage-meter.json`) |
| **ChatGPT (Codex)** | Weekly and 5-hour limits | Latest `rate_limits` entry in the newest matching log under `~/.codex/sessions/` |
| **Antigravity** | Gemini Models, Claude and GPT models (weekly + 5-hour) | `agy -p /usage --print-timeout 40s` |

Claude and Antigravity use a 5-minute local cache in `~/.cache/ai-usage-meter/`. If a refresh fails, the last good reading is preserved with its age. Uninstalled providers are automatically hidden in the menu bar and main window.

The menu-bar app starts with only the system `PATH`, so `claude` and `agy` are also looked up in `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`. A CLI installed anywhere else (under nvm, asdf, or mise, for example) is found by the CLI and MCP server, which inherit your shell's `PATH`, but shows as not installed in the app.

`~/.claude/usage-meter.json` is not created by this project. It is an optional file that your own Claude Code status line script can write, with `at` (epoch seconds), `seven_day` and `five_hour` (percent used), and `seven_day_resets_at` and `five_hour_resets_at` (epoch seconds). It fills in when `/usage` is unavailable or omits a window, and a weekly reading that differs from `/usage` is shown as a note.

## Configuration (optional)

Create `~/.config/ai-usage-meter/config.json` to choose which providers to poll or override the default 80% `low` warning threshold per pool/window:

```json
{
  "providers": ["Claude", "ChatGPT"],
  "bars": {
    "Claude": {
      "All models": {
        "weekly": 88
      }
    }
  }
}
```

Use the exact provider, pool, and window names from `--json` as keys.

## How forecasting and risk work

Every poll from the app, CLI, or MCP appends new samples to `~/Library/Application Support/ai-usage-meter/history.sqlite3` (14-day retention).

- **Hourly burn rate:** measured from samples within the last hour (requires at least 5 minutes of coverage within the current reset segment) and used to forecast 5-hour windows.
- **Weekly pace:** measured across up to 24 hours within the current uninterrupted segment (requires at least 6 hours of coverage) so one busy hour doesn’t trigger false weekly alarms.
- **At risk:** flagged when projected exhaustion occurs before the reported reset time, or when usage is `≥ 90%` and still available. Once a stale reading’s reported reset time passes (`as_of < resets_at <= now`), the alarm clears cleanly until refreshed.

## Shortcuts & menu bar

- **Click capsule** or press **`⌃⌥⇧U`**: open/focus or hide the window from any app or Space
- **`Esc`** or **`⌘W`**: hide the window
- **`⌘R`**: force-refresh all providers
- **Bell icon**: toggle native macOS notifications for newly `At risk`, newly `Out`, or reset-to-available transitions
- **Hover any chart**: scrub exact timestamps and percentages across both history and projected trend lines
- **Compact menu bar**: hides percentage numbers and burn-rate bars, keeping only the rings and alert badges

## CLI

Run directly from this directory with Python 3.9+:

```sh
/usr/bin/python3 -B usage.py              # formatted table
/usr/bin/python3 -B usage.py --json       # structured JSON with burn rates & forecasts
/usr/bin/python3 -B usage.py --history    # retained SQLite series (no polling)
/usr/bin/python3 -B usage.py --snapshot   # full app payload (pools + history)
/usr/bin/python3 -B usage.py --menubar    # one-line menu bar summary
/usr/bin/python3 -B usage.py --json --refresh
```

## MCP server

Register `mcp_server.py` over stdio so agents can inspect usage or gate long tasks before starting them (keep the repo at the registered path):

**Claude Code**
```sh
claude mcp add --scope user --transport stdio ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

**Codex**
```sh
codex mcp add ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

**Antigravity**
```sh
agy mcp add ai_usage -- /usr/bin/python3 -B "$PWD/mcp_server.py"
```

Exposed tools:
- `ai_usage(provider?, refresh?)`: returns current JSON rows plus a concise summary of out, low, and at-risk windows.
- `ai_usage_can_start(provider, pool)`: answers yes/no before starting work, blocking when a window is out, low, unknown, or at risk. A reading taken before a reset that has since passed does not block.

## Development & offline tests

See [CONTRIBUTING.md](CONTRIBUTING.md) for the repository layout and architecture notes.

```sh
# Run the full offline unit test suite (uses fake CLIs and fixture logs)
/usr/bin/python3 -B -m unittest -v

# Build only (without installing to ~/Applications) and run Swift self-tests
./build.sh
"build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter" --self-test

# Render 2x light & dark preview PNGs offline from checked-in fixtures
binary="build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter"
"$binary" --render-preview docs/ordinary-day --fixture fixtures/ordinary-day.json
"$binary" --render-preview docs/bad-day --fixture fixtures/bad-day.json
"$binary" --render-preview docs/2026-12-03 --fixture fixtures/2026-12-03.json
```

## License

[MIT](LICENSE). AI Usage Meter is an independent open-source project and is not affiliated with Anthropic, OpenAI, or Google.
