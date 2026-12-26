#!/bin/bash
# Wrist Agent — one-command setup.        bash setup.sh
# Safe to re-run any time: finished steps are skipped.
#   bash setup.sh --xcode    only regenerate and open the Xcode project
set -euo pipefail
trap 'echo; echo "  ✗ Setup stopped (line $LINENO). The lines above say why — see Troubleshooting in README.md."' ERR

# bash doesn't read zsh's profile, so find Homebrew ourselves.
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do if [ -x "$b" ]; then eval "$("$b" shellenv)"; break; fi; done
export PATH="$HOME/.local/bin:$PATH"

cd "$(dirname "$0")"
ROOT="$(pwd)"
WA="$HOME/.wrist-agent"            # private per-Mac state: tokens, Mac agent config
ENVF="$ROOT/.wristagent.env"       # your answers (git-ignored)
mkdir -p "$WA"; chmod 700 "$WA"

say()  { printf "\n\033[1;34m▶ %s\033[0m\n" "$*"; }
ok()   { printf "  \033[32m✓ %s\033[0m\n" "$*"; }
warn() { printf "  \033[33m! %s\033[0m\n" "$*"; }
ask()  { local a; read -r -p "  $1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }
ask_yes() { local a; read -r -p "  $1 [Y/n] " a; [[ ! "$a" =~ ^[Nn] ]]; }
prompt_default() { local a; read -r -p "  $1 [$2]: " a; printf %s "${a:-$2}"; }
UA="Mozilla/5.0 (Macintosh) WristAgentSetup/2"

# ---------- tools ----------
say "Checking tools"
if ! command -v brew >/dev/null; then
  warn "Homebrew is needed. Install it with:"
  echo '    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
  echo "  then run  bash setup.sh  again."; exit 1
fi
if ! xcode-select -p 2>/dev/null | grep -q Xcode.app; then
  warn "Install Xcode from the App Store, open it once, then run this again."; exit 1
fi
for pkg in node xcodegen qrencode; do
  command -v "$pkg" >/dev/null || { echo "  Installing ${pkg}…"; brew install "$pkg" >/dev/null; }
done
ok "Homebrew, Xcode, Node, XcodeGen, qrencode"

# ---------- your details (asked once) ----------
[ -f "$ENVF" ] && source "$ENVF"
if [ -z "${WA_BUNDLE_ID:-}" ]; then
  say "About you (asked once, saved in .wristagent.env)"
  first="$(id -F 2>/dev/null | awk '{print $1}')"
  WA_NAME="$(prompt_default "Your first name (the agent uses it)" "${first:-friend}")"
  tz="$(readlink /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##')"
  WA_TZ="$(prompt_default "Your time zone" "${tz:-UTC}")"
  # Apple team ID from your Apple Development certificate, if Xcode has made one.
  team="$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | grep -Eo 'OU ?= ?[A-Z0-9]{10}' | grep -Eo '[A-Z0-9]{10}$' || true)"
  if [ -z "$team" ]; then
    warn "No Apple signing team found yet. That's fine: in Xcode › Settings › Accounts sign in with your Apple ID,"
    warn "then re-run  bash setup.sh --xcode  — or just pick your team in Xcode when it asks."
  fi
  WA_TEAM_ID="$(prompt_default "Apple team ID" "${team:-}")"
  user="$(whoami | tr -cd 'a-z0-9')"
  WA_BUNDLE_ID="$(prompt_default "App ID (must be unique to you)" "com.${user:-me}.wristagent")"
  cat > "$ENVF" <<EOF
WA_NAME="$WA_NAME"
WA_TZ="$WA_TZ"
WA_TEAM_ID="$WA_TEAM_ID"
WA_BUNDLE_ID="$WA_BUNDLE_ID"
EOF
  ok "saved"
fi
export WA_TEAM_ID WA_BUNDLE_ID

make_xcode() {
  cd "$ROOT"
  xcodegen generate --quiet
  ok "WristAgent.xcodeproj ready"
  open WristAgent.xcodeproj
}
if [ "${1:-}" = "--xcode" ]; then say "Xcode project"; make_xcode; exit 0; fi

# ---------- Cloudflare ----------
say "Cloudflare (free account is fine)"
cd "$ROOT/backend"
WR="npx --yes wrangler@4"
[ -z "${CLOUDFLARE_API_TOKEN:-}" ] && [ -f "$WA/cf_token" ] && export CLOUDFLARE_API_TOKEN="$(cat "$WA/cf_token")"
cf_ok() { $WR d1 list --json >"$WA/wrangler.log" 2>&1; }
if ! cf_ok; then
  echo "  Signing in: a Cloudflare page will open — click Allow, then come back here."
  $WR login || true
fi
if ! cf_ok; then
  cat <<'MSG'

  Browser sign-in didn't stick, so let's use an API token instead (one time):
    1. On the page that opens, click "Create Token", then "Use template" next to "Edit Cloudflare Workers".
    2. Under Permissions click "+ Add more" and add:  Account › D1 › Edit
    3. Choose your account, then "Continue to summary" › "Create Token", and copy it.
MSG
  open "https://dash.cloudflare.com/profile/api-tokens" 2>/dev/null || true
  read -r -s -p "  Paste the token (hidden) and press Enter: " CF; echo
  export CLOUDFLARE_API_TOKEN="$CF"
  cf_ok || { warn "Cloudflare didn't accept that token:"; cat "$WA/wrangler.log"; exit 1; }
  printf %s "$CF" > "$WA/cf_token"; chmod 600 "$WA/cf_token"
fi
ok "connected"

db_id() { $WR d1 list --json 2>/dev/null | python3 -c 'import json,sys
try: print(next(d.get("uuid") or d.get("database_id") for d in json.load(sys.stdin) if d.get("name")=="wrist-agent"))
except Exception: print("")'; }
DB_ID="$(db_id)"
if [ -z "$DB_ID" ]; then
  echo "  Creating the wrist-agent database…"
  $WR d1 create wrist-agent >/dev/null
  DB_ID="$(db_id)"
fi
[ -n "$DB_ID" ] || { warn "Couldn't find or create the database."; exit 1; }
# ---------- model ----------
if [ -z "${WA_PROVIDER:-}" ]; then
  say "Which AI should run the agent? (asked once)"
  echo "    1) OpenAI   2) Claude (Anthropic)   3) Another OpenAI-compatible API (OpenRouter, Groq, Gemini…)"
  case "$(prompt_default "Choose 1, 2 or 3" "1")" in
    2) WA_PROVIDER=anthropic ;;
    3) WA_PROVIDER=openai-compatible
       WA_MODEL_BASE_URL="$(prompt_default "API base URL" "https://openrouter.ai/api/v1")"
       WA_MODEL="$(prompt_default "Model name (as the API spells it)" "")" ;;
    *) WA_PROVIDER=openai ;;
  esac
  { echo "WA_PROVIDER=\"$WA_PROVIDER\""; echo "WA_MODEL=\"${WA_MODEL:-}\""; echo "WA_MODEL_BASE_URL=\"${WA_MODEL_BASE_URL:-}\""; } >> "$ENVF"
fi
sed -i '' -e "s/^database_id = .*/database_id = \"$DB_ID\"/" \
          -e "s#^MODEL_PROVIDER = \"[^\"]*\"#MODEL_PROVIDER = \"$WA_PROVIDER\"#" \
          -e "s#^MODEL = \"[^\"]*\"#MODEL = \"${WA_MODEL:-}\"#" \
          -e "s#^MODEL_BASE_URL = \"[^\"]*\"#MODEL_BASE_URL = \"${WA_MODEL_BASE_URL:-}\"#" \
          -e "s#^USER_NAME = .*#USER_NAME = \"${WA_NAME//\"/}\"#" \
          -e "s#^TIMEZONE = .*#TIMEZONE = \"$WA_TZ\"#" wrangler.toml
echo "  Creating tables (type y and press Enter if asked)…"
$WR d1 execute wrist-agent --remote --file=schema.sql
ok "database ready"

SECRETS="$($WR secret list 2>/dev/null || echo "[]")"
has() { echo "$SECRETS" | grep -qw "$1"; }
put() { printf %s "$2" | $WR secret put "$1" >/dev/null; ok "saved secret $1"; }

GATEWAY_TOKEN=""
if [ -f "$WA/gateway_token" ] && has GATEWAY_TOKEN; then
  GATEWAY_TOKEN="$(cat "$WA/gateway_token")"
elif has GATEWAY_TOKEN && ! ask_yes "Your server has an app password this Mac doesn't know, so it can't show the pairing QR code. Make a new one? (apps already paired will need to scan the new code)"; then
  warn "keeping the existing password — enter it in the iPhone app's Settings yourself"
else
  GATEWAY_TOKEN="$(openssl rand -hex 32)"; put GATEWAY_TOKEN "$GATEWAY_TOKEN"
fi
if [ -n "$GATEWAY_TOKEN" ]; then printf %s "$GATEWAY_TOKEN" > "$WA/gateway_token"; chmod 600 "$WA/gateway_token"; fi

if [ -f "$WA/mac_token" ] && has MAC_TOKEN; then
  MAC_TOKEN="$(cat "$WA/mac_token")"
else
  MAC_TOKEN="$(openssl rand -hex 32)"; put MAC_TOKEN "$MAC_TOKEN"
  printf %s "$MAC_TOKEN" > "$WA/mac_token"; chmod 600 "$WA/mac_token"
fi

if [ "$WA_PROVIDER" = anthropic ] && ! has ANTHROPIC_API_KEY; then
  echo "  Create a Claude API key at https://platform.claude.com (API keys page; needs API billing)."
  read -r -s -p "  Paste your Anthropic API key (hidden): " KEY; echo
  put ANTHROPIC_API_KEY "$KEY"
fi
if [ "$WA_PROVIDER" = openai-compatible ] && ! has MODEL_API_KEY; then
  read -r -s -p "  Paste the API key for $WA_MODEL_BASE_URL (hidden; Enter if none): " KEY; echo
  if [ -n "$KEY" ]; then put MODEL_API_KEY "$KEY"; fi
fi
if ! has OPENAI_API_KEY && ! has TRANSCRIPTION_API_KEY; then
  if [ "$WA_PROVIDER" = openai ]; then echo "  The agent runs on OpenAI."
  else echo "  Speech-to-text uses OpenAI (or see README › Choosing a model to use Groq instead)."; fi
  echo "  Create a key at https://platform.openai.com/api-keys (needs API billing)."
  read -r -s -p "  Paste your OpenAI API key (hidden): " KEY; echo
  put OPENAI_API_KEY "$KEY"
fi

echo "  Deploying…"
OUT="$($WR deploy 2>&1)" || { echo "$OUT"; exit 1; }
URL="$(echo "$OUT" | grep -Eo 'https://[A-Za-z0-9.-]+\.workers\.dev' | head -1)"
if [ -z "$URL" ]; then echo "$OUT" | tail -5; warn "Couldn't read your Worker's address from the output above."; exit 1; fi
sed -i '' '/^WA_URL=/d' "$ENVF"; echo "WA_URL=\"$URL\"" >> "$ENVF"
ok "live at $URL"
sleep 3
if curl -s -A "$UA" "$URL/health" | grep -q '"configured"'; then ok "health check passed"; else warn "health check not passing yet — open $URL/health"; fi

# ---------- Google: Gmail, Calendar, Tasks, Drive (optional) ----------
say "Google: Gmail, Calendar, Tasks, Drive (optional)"
if has GOOGLE_REFRESH_TOKEN && ! ask "Google is connected. Sign in again (e.g. to add Calendar, Tasks and Drive)?"; then ok "keeping your current sign-in"
elif has GOOGLE_REFRESH_TOKEN || ask "Connect Google now? You need a Google OAuth Desktop client — see README › Gmail."; then
  GJSON="$(ls -t "$HOME"/Downloads/client_secret_*.json 2>/dev/null | head -1 || true)"
  if [ -n "$GJSON" ] && ask_yes "Use the client file you downloaded ($(basename "$GJSON"))?"; then
    python3 "$ROOT/mac/google_auth.py" "$GJSON" "$ROOT/backend"
  else
    read -r -p "  Client ID: " GID
    read -r -s -p "  Client secret (hidden): " GSECRET; echo
    python3 "$ROOT/mac/google_auth.py" "$GID" "$GSECRET" "$ROOT/backend"
  fi
else ok "skipped — run  bash setup.sh  again any time to add it"; fi

# ---------- Mac agent ----------
say "Mac agent (Claude Code, music, Calendar, Reminders)"
if [ -f "$WA/config.json" ]; then
  URL="$URL" MAC_TOKEN="$MAC_TOKEN" python3 - "$WA/config.json" <<'EOF'
import json, os, sys
p = sys.argv[1]; c = json.load(open(p))
c["worker_url"] = os.environ["URL"]; c["mac_token"] = os.environ["MAC_TOKEN"]
open(p, "w").write(json.dumps(c, indent=2) + "\n")
EOF
fi
WA_URL="$URL" WA_MAC_TOKEN="$MAC_TOKEN" bash "$ROOT/mac/install.sh"

# ---------- Xcode ----------
say "Xcode project"
make_xcode

# ---------- pair the iPhone ----------
say "Last steps"
cat <<EOF
  1. In Xcode, choose your iPhone at the top and press ▶ (Run).
     Then switch the scheme to WristAgentWatch, choose your Apple Watch, and press ▶ again.
EOF
if [ -n "$GATEWAY_TOKEN" ]; then
  LINK="wristagent://setup?url=$URL&token=$GATEWAY_TOKEN"
  echo "  2. Point your iPhone Camera at this code and tap the Wrist Agent link."
  echo "     It's also opening as a picture, in case it doesn't fit here:"
  echo
  qrencode -t ANSIUTF8 -m 2 "$LINK"
  QR="$WA/pair-qr.png"
  qrencode -s 12 -o "$QR" "$LINK" && chmod 600 "$QR" && open "$QR" 2>/dev/null || true
  echo "     (Keep this code private — it's your access key. Re-show it with:  bash setup.sh)"
else
  echo "  2. In the iPhone app › Settings, enter $URL and your existing gateway token."
fi
echo "  3. Open Wrist Agent on your Watch and tap Ask agent. 🎉"
