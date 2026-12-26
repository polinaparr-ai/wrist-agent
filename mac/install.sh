#!/bin/bash
# Installs the Wrist Agent Mac agent so it runs in the background whenever you're logged in.
# Re-run any time to update; your config (~/.wrist-agent/config.json) is kept.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
WA="$HOME/.wrist-agent"
LABEL="com.wristagent.mac"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
mkdir -p "$WA" "$HOME/Library/LaunchAgents"

PY=/usr/bin/python3
[ -x "$PY" ] || PY="$(command -v python3)"
echo "Using Python: $PY ($("$PY" --version))"

# Copy out of Downloads: background jobs can't read ~/Downloads without extra macOS permissions.
cp "$DIR/agent.py" "$WA/agent.py"
cp "$DIR/messaging.py" "$WA/messaging.py"

echo "Building the Calendar/Reminders helper…"
swiftc -O "$DIR/runner.swift" -o "$WA/wa-runner"
swiftc -O "$DIR/eventkit_helper.swift" -o "$WA/wa-eventkit" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$DIR/helper-Info.plist"
codesign -s - -f --identifier com.wristagent.eventkit "$WA/wa-eventkit"

if [ ! -f "$WA/config.json" ]; then
  echo
  URL="${WA_URL:-}"
  if [ -z "$URL" ]; then
    read -r -p "Gateway URL (https://wrist-agent.<you>.workers.dev): " URL
  fi
  TOKEN="${WA_MAC_TOKEN:-}"
  [ -n "$TOKEN" ] || { read -r -s -p "MAC_TOKEN (the same value you set with wrangler): " TOKEN; echo; }
  echo "Projects Claude Code may work in. Enter name=path, one per line, blank line to finish."
  echo "  e.g.  blog=~/code/my-blog   (leave empty to skip)"
  PROJECTS=""
  while read -r -p "> " LINE && [ -n "$LINE" ]; do PROJECTS+="$LINE"$'\n'; done
  CLAUDE="$(command -v claude || echo "$HOME/.local/bin/claude")"
  CODEX="$(command -v codex || echo codex)"
  URL="$URL" TOKEN="$TOKEN" PROJECTS="$PROJECTS" CLAUDE="$CLAUDE" CODEX="$CODEX" "$PY" - "$WA/config.json" <<'EOF'
import json, os, sys
projects = {}
for line in os.environ["PROJECTS"].splitlines():
    if "=" in line:
        name, path = line.split("=", 1)
        projects[name.strip()] = path.strip()
cfg = {
  "worker_url": os.environ["URL"].rstrip("/"),
  "mac_token": os.environ["TOKEN"],
  "projects": projects,
  "coder": "claude",
  "claude_path": os.environ["CLAUDE"],
  "claude_args": ["--permission-mode", "acceptEdits"],
  "codex_path": os.environ["CODEX"],
  "codex_args": ["--full-auto"],
  "code_timeout_minutes": 30,
  "youtube_api_key": ""
}
open(sys.argv[1], "w").write(json.dumps(cfg, indent=2) + "\n")
EOF
  chmod 600 "$WA/config.json"
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$WA/wa-runner</string><string>$PY</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$WA/agent.log</string>
  <key>StandardErrorPath</key><string>$WA/agent.log</string>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
</dict></plist>
EOF

echo
"$PY" "$WA/agent.py" --check || echo "⚠️  Fix the items above in $WA/config.json, then re-run this script."

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo
echo "✅ Mac agent running. Allow the Calendar and Reminders prompts if they appear."
echo "   Log: tail -f $WA/agent.log"
