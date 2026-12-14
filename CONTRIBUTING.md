# Contributing to AI Usage Meter

Contributions, bug reports, and new provider integrations are welcome!

## Repository layout

```text
ai-usage-meter/
├── usage.py                # Core provider polling, SQLite history, burn-rate & risk math
├── mcp_server.py           # Stdio MCP server exposing ai_usage & ai_usage_can_start
├── macos/                  # Native macOS 13+ SwiftUI / Swift Charts app
│   ├── MenuBar.swift       # Status item, standalone window, global hotkey, notifications
│   ├── UsageModel.swift    # JSON decoding, formatting, post-reset & icon helpers
│   ├── Capsule.swift       # Menu-bar capsule, rings, burn-rate bars
│   ├── DashboardView.swift # Two-column dashboard, metric grid, hover-scrubbing charts
│   ├── Preview.swift       # Offline 2x PNG renderer (--render-preview) and --self-test
│   └── LaunchAgent.plist.template
├── build.sh                # Compiles macOS .app bundle with swiftc (no Xcode project)
├── install.sh              # Builds locally and installs into ~/Applications + LaunchAgent
├── uninstall.sh            # Stops LaunchAgent and removes installed app
├── tests/                  # Offline Python unit tests (usage, history, MCP)
├── fixtures/               # Checked-in snapshot fixtures used by tests & previews
├── docs/                   # Rendered preview PNGs
└── .github/workflows/ci.yml
```

## Design principles

- **Zero external dependencies:** Python stdlib only (`usage.py`, `mcp_server.py`) and Apple system frameworks only (`AppKit`, `SwiftUI`, `Charts`, `Carbon`, `UserNotifications`).
- **Single source of truth:** All provider parsing, history storage, burn-rate calculation, risk assessment, and menu-slot selection live in `usage.py`. The CLI, MCP server, and macOS app all consume the same JSON snapshot.
- **Offline-first testing:** Every test runs hermetically with fake CLIs and fixture logs. No live credentials or network access are required.

## Running checks locally

```sh
# 1. Shell script syntax checks (CI also runs ShellCheck at warning severity)
sh -n build.sh install.sh uninstall.sh

# 2. Python unit tests (parsers, SQLite history, forecasting, MCP)
/usr/bin/python3 -B -m unittest -v

# 3. Build macOS app bundle and run Swift model self-tests
./build.sh
"build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter" --self-test

# 4. Regenerate preview PNGs (if UI changed)
binary="build/AI Usage Meter.app/Contents/MacOS/AIUsageMeter"
"$binary" --render-preview docs/ordinary-day --fixture fixtures/ordinary-day.json
"$binary" --render-preview docs/bad-day --fixture fixtures/bad-day.json
"$binary" --render-preview docs/2026-12-03 --fixture fixtures/2026-12-03.json
```

## Adding a new provider

1. Add a local reader and parser in `usage.py` returning normalized `pool_row(...)` dictionaries, and register it in `PROVIDERS` and `collect_snapshot`.
2. Add the provider name (and optional app icon / custom glyph) in `macos/UsageModel.swift`.
3. Add hermetic parser/error/cache tests under `tests/test_usage.py`.
4. Verify all checks above pass before opening a pull request.
