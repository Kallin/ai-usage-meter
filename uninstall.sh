#!/bin/sh
set -eu

purge=0
for arg in "$@"; do
    case "$arg" in
        --purge) purge=1 ;;
        -h|--help)
            cat <<'EOF'
Usage: ./uninstall.sh [--purge]

Stops AI Usage Meter and removes the LaunchAgent and ~/Applications/AI Usage Meter.app.

Options:
  --purge   Also delete local history, cache, config files, and preferences.
EOF
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$arg" >&2
            exit 1
            ;;
    esac
done

uid=$(id -u)
app_dest="$HOME/Applications/AI Usage Meter.app"
plist_dest="$HOME/Library/LaunchAgents/local.ai-usage-meter.plist"

launchctl bootout "gui/$uid/local.ai-usage-meter" >/dev/null 2>&1 || true
pkill -x AIUsageMeter >/dev/null 2>&1 || true

if [ -f "$plist_dest" ]; then
    rm -f "$plist_dest"
    printf 'Removed %s\n' "$plist_dest"
fi

if [ -d "$app_dest" ]; then
    rm -rf "$app_dest"
    printf 'Removed %s\n' "$app_dest"
fi

if [ "$purge" -eq 1 ]; then
    rm -rf "$HOME/Library/Application Support/ai-usage-meter" \
           "$HOME/.cache/ai-usage-meter" \
           "$HOME/.config/ai-usage-meter"
    defaults delete local.ai-usage-meter >/dev/null 2>&1 || true
    printf 'Removed local history, cache, configuration, and preferences.\n'
else
    printf 'Kept local history and config. Run ./uninstall.sh --purge to remove them too.\n'
fi

printf 'AI Usage Meter uninstalled.\n'
