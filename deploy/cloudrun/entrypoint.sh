#!/bin/sh
# Starts mcp-auth-proxy, which runs email-mcp over stdio and serves it at /mcp.
#
# Mounted by Cloud Run:
#   /secrets/email/config.toml  Secret Manager: email-mcp config (accounts and settings)
#   /persist                    Cloud Storage bucket: proxy sign-in state, kept across cold starts
# Env (set on the service): EXTERNAL_URL, GOOGLE_CLIENT_ID, GOOGLE_ALLOWED_USERS,
#   GOOGLE_CLIENT_SECRET (from Secret Manager), PORT (from Cloud Run)
set -eu
umask 077

DATA_DIR=/tmp/proxy-data
PERSIST_DIR=/persist/proxy-data
CONFIG_DIR="$XDG_CONFIG_HOME/email-mcp"

mkdir -p "$CONFIG_DIR" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$DATA_DIR"

# Copy the config to a writable place (the server may rewrite it, e.g. refreshed OAuth tokens).
cp /secrets/email/config.toml "$CONFIG_DIR/config.toml"
[ -s "$CONFIG_DIR/config.toml" ] || { echo "[entrypoint] email-mcp config missing"; exit 1; }

# The proxy panics on an empty or partial signing key, so only a key that is a whole
# PEM block counts as usable state.
# The proxy also needs its 32-byte HMAC secret: a short or empty one breaks the
# authorize step ("server_error") even though registration still works.
key_ok() {
  [ -s "$1/private_key.pem" ] && grep -q -- '-----END ' "$1/private_key.pem" || return 1
  secret_bytes=$(wc -c 2>/dev/null < "$1/secret") || secret_bytes=0
  [ $((secret_bytes + 0)) -ge 32 ]
}

# Restore the proxy's signing keys, registered clients and issued tokens. A failed or
# partial copy (gcsfuse can return "Stale file handle" while another instance writes)
# must not be used: start clean instead, and clients sign in again.
if [ -d "$PERSIST_DIR" ]; then
  if cp -R "$PERSIST_DIR/." "$DATA_DIR/" && key_ok "$DATA_DIR"; then
    echo "[entrypoint] proxy state restored"
  else
    echo "[entrypoint] restore of proxy state failed or key invalid; starting clean, clients must sign in again"
    rm -rf "$DATA_DIR"
    mkdir -p "$DATA_DIR"
  fi
  chmod -R go-rwx "$DATA_DIR"
fi

# Save only state from a proxy that started (valid key), so a crash can never write a
# broken key back to the bucket and lock every later instance into the same crash.
save_state() {
  if ! key_ok "$DATA_DIR"; then
    echo "[entrypoint] proxy state not saved: signing key missing or invalid"
    return 0
  fi
  mkdir -p "$PERSIST_DIR" && cp -R "$DATA_DIR/." "$PERSIST_DIR/" \
    && echo "[entrypoint] proxy state saved" \
    || echo "[entrypoint] saving proxy state failed"
}

mcp-auth-proxy \
  --listen ":${PORT:-8080}" \
  --no-auto-tls \
  --external-url "$EXTERNAL_URL" \
  --data-path "$DATA_DIR" \
  --http-streaming-only \
  -- node /app/dist/main.js stdio &
PROXY_PID=$!

# Cloud Run sends SIGTERM before stopping an idle instance: stop the proxy so its
# database is closed, then save it to the bucket.
on_term() {
  kill -TERM "$PROXY_PID" 2>/dev/null || true
  wait "$PROXY_PID" 2>/dev/null || true
  save_state
  exit 0
}
trap on_term TERM INT

# No periodic saves: copying the database while the proxy has it open could save a
# torn file. If an instance is ever stopped without SIGTERM, claude.ai just signs in again.
STATUS=0
wait "$PROXY_PID" || STATUS=$?
save_state
exit "$STATUS"
