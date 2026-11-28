#!/bin/bash
# Idempotent OmniRoute bring-up for a cloud session/container.
# Binds to loopback only, generates a random admin password + API key on first
# run in this session, and auto-connects any supported provider whose key is
# already in the environment. Safe to re-run; does nothing if already set up.
set -uo pipefail

BASE_URL="http://127.0.0.1:20128"
STATE_DIR="$HOME/.omniroute-session"
PASS_FILE="$STATE_DIR/admin-password.txt"
KEY_FILE="$STATE_DIR/api-key.txt"
LOG_FILE="$STATE_DIR/server.log"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
umask 077

if ! command -v omniroute >/dev/null 2>&1; then
  echo "Installing OmniRoute CLI..."
  npm install -g omniroute >/dev/null 2>&1 || { echo "ERROR: npm install -g omniroute failed"; exit 1; }
fi

health() { curl -s -m 2 "$BASE_URL/api/health" 2>/dev/null; }

if [ -z "$(health)" ]; then
  echo "Starting OmniRoute server on 127.0.0.1 (never a public interface)..."
  OMNIROUTE_SERVER_HOST=127.0.0.1 nohup omniroute serve --no-open --headless --no-tray >> "$LOG_FILE" 2>&1 &
  for _ in $(seq 1 90); do [ -n "$(health)" ] && break; sleep 2; done
  [ -z "$(health)" ] && { echo "ERROR: server did not come up, see $LOG_FILE"; exit 1; }
fi
echo "OmniRoute is up at $BASE_URL"

if [ ! -f "$PASS_FILE" ]; then
  PW=$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)
  omniroute setup --non-interactive --password "$PW" >/dev/null 2>&1
  printf '%s\n' "$PW" > "$PASS_FILE"
fi

if [ ! -f "$KEY_FILE" ]; then
  COOKIE="$STATE_DIR/cookie.jar"
  LOGIN_BODY=$(jq -n --arg p "$(cat "$PASS_FILE")" '{password:$p}')
  # just-set passwords can take a moment to be picked up by the running server
  for _ in $(seq 1 10); do
    LOGIN_OK=$(printf '%s' "$LOGIN_BODY" | curl -s -o /dev/null -w '%{http_code}' -c "$COOKIE" \
      -H 'Content-Type: application/json' -d @- "$BASE_URL/api/auth/login")
    [ "$LOGIN_OK" = "200" ] && break
    sleep 1
  done
  if [ "$LOGIN_OK" = "200" ]; then
    curl -s -b "$COOKIE" -H 'Content-Type: application/json' -d '{"name":"claude-session"}' "$BASE_URL/api/keys" \
      | jq -r '.key // empty' > "$KEY_FILE"
  fi
  rm -f "$COOKIE"
fi
[ -s "$KEY_FILE" ] && echo "OmniRoute API key: $KEY_FILE" || echo "WARNING: could not create an OmniRoute API key"

# provider env var -> omniroute provider id
declare -A PROVIDERS=(
  [ANTHROPIC_API_KEY]=anthropic [OPENAI_API_KEY]=openai [GEMINI_API_KEY]=gemini
  [GROQ_API_KEY]=groq [MISTRAL_API_KEY]=mistral [OPENROUTER_API_KEY]=openrouter
  [DEEPSEEK_API_KEY]=deepseek [CEREBRAS_API_KEY]=cerebras [XAI_API_KEY]=xai
  [TOGETHER_API_KEY]=together
)
CONFIGURED=$(omniroute providers list 2>/dev/null | awk 'NR>2{print $2}')
CONNECTED=0
for envvar in "${!PROVIDERS[@]}"; do
  pid=${PROVIDERS[$envvar]}
  if [ -n "${!envvar:-}" ] && ! grep -qx "$pid" <<< "$CONFIGURED"; then
    if omniroute providers add "$pid" --name "$pid" --credential-env "$envvar" --yes >/dev/null 2>&1; then
      echo "Connected provider: $pid (from \$$envvar)"
    fi
  fi
  [ -n "${!envvar:-}" ] && CONNECTED=1
done

if [ "$CONNECTED" = 0 ] && [ -z "$CONFIGURED" ]; then
  echo "No provider connected. Ask the user which provider's API key to add, then set that env var and re-run this script."
fi

echo "Base URL: $BASE_URL"
echo "Admin password: $PASS_FILE"
echo "API key file: $KEY_FILE"
