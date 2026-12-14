#!/bin/sh
set -eu

cd "$(dirname "$0")"
project_dir=$(pwd -P)

register_login=1
for arg in "$@"; do
    case "$arg" in
        --no-login) register_login=0 ;;
        -h|--help)
            cat <<'EOF'
Usage: ./install.sh [--no-login]

Builds AI Usage Meter locally and installs it into ~/Applications.
By default, also registers a LaunchAgent so it starts at login and launches it now.

Options:
  --no-login   Install to ~/Applications and open once without adding a LaunchAgent.
EOF
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$arg" >&2
            exit 1
            ;;
    esac
done

if [ "$(uname -s)" != "Darwin" ]; then
    printf 'AI Usage Meter requires macOS 13 or newer.\n' >&2
    exit 1
fi

major_ver=$(sw_vers -productVersion | cut -d. -f1)
if [ "$major_ver" -lt 13 ]; then
    printf 'AI Usage Meter requires macOS 13 or newer (found %s).\n' "$(sw_vers -productVersion)" >&2
    exit 1
fi

# /usr/bin/swiftc exists as a stub even without the tools, so ask xcode-select.
if ! xcode-select -p >/dev/null 2>&1; then
    printf 'Xcode Command Line Tools are required. Install them with:\n  xcode-select --install\n' >&2
    exit 1
fi

if [ ! -x /usr/bin/python3 ]; then
    printf '/usr/bin/python3 is required.\n' >&2
    exit 1
fi

printf 'Building AI Usage Meter...\n'
./build.sh

uid=$(id -u)
app_dest="$HOME/Applications/AI Usage Meter.app"
plist_dest="$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"

mkdir -p "$HOME/Applications"

# Stop any running LaunchAgent copy before replacing the bundle.
launchctl bootout "gui/$uid/local.ai-usage-meter" >/dev/null 2>&1 || true
pkill -x AIUsageMeter >/dev/null 2>&1 || true

rm -rf "$app_dest"
ditto "$project_dir/build/AI Usage Meter.app" "$app_dest"

if [ "$register_login" -eq 1 ]; then
    mkdir -p "$HOME/Library/LaunchAgents"
    cp "$project_dir/macos/LaunchAgent.plist.template" "$plist_dest"
    plutil -replace Program -string "$app_dest/Contents/MacOS/AIUsageMeter" "$plist_dest"
    # launchd may still be removing the previous job, which fails the bootstrap
    # with "5: Input/output error". Give it a few seconds.
    attempt=1
    until launchctl bootstrap "gui/$uid" "$plist_dest" 2>/dev/null; do
        if [ "$attempt" -ge 5 ]; then
            printf 'Installed %s, but launchd would not start it. Try again with:\n' "$app_dest" >&2
            printf '  launchctl bootstrap gui/%s "%s"\n' "$uid" "$plist_dest" >&2
            exit 1
        fi
        attempt=$((attempt + 1))
        sleep 1
    done
    printf '\nInstalled %s and started via LaunchAgent (starts at login).\n' "$app_dest"
else
    # An earlier install may have registered the LaunchAgent.
    rm -f "$plist_dest"
    open "$app_dest"
    printf '\nInstalled %s and launched (not registered to start at login).\n' "$app_dest"
fi

cat <<EOF

Tips:
  - Click the menu-bar capsule or press Control+Option+Shift+U to toggle the window.
  - Uninstalled providers are hidden automatically.
  - To uninstall later: ./uninstall.sh

Optional MCP server registration (keeps this checkout at its current path):
  Claude Code: claude mcp add --scope user --transport stdio ai_usage -- /usr/bin/python3 -B "$project_dir/mcp_server.py"
  Codex:       codex mcp add ai_usage -- /usr/bin/python3 -B "$project_dir/mcp_server.py"
  Antigravity: agy mcp add ai_usage -- /usr/bin/python3 -B "$project_dir/mcp_server.py"
EOF
