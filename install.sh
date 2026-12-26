#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

BIN="$HOME/.local/bin/clipoptim"
PLIST="$HOME/Library/LaunchAgents/local.clipoptim.plist"
LOG="$HOME/Library/Logs/clipoptim.log"
DOMAIN="gui/$(id -u)"

mkdir -p "$(dirname "$BIN")"
swiftc -O clipoptim.swift -o "$BIN"

sed -e "s|__BIN__|$BIN|" -e "s|__LOG__|$LOG|g" local.clipoptim.plist > "$PLIST"
launchctl bootout "$DOMAIN/local.clipoptim" 2>/dev/null || true
# bootout returns before the old job is gone; bootstrapping too early fails with "Input/output error".
for _ in {1..25}; do
    launchctl print "$DOMAIN/local.clipoptim" >/dev/null 2>&1 || break
    sleep 0.2
done
launchctl bootstrap "$DOMAIN" "$PLIST"

echo "clipoptim running. Log: $LOG"
