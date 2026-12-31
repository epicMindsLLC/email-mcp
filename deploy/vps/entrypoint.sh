#!/bin/sh
# VPS entrypoint: mcp-auth-proxy runs email-mcp over stdio and serves it at /mcp.
#
# Unlike Cloud Run, the container is long-lived and /data is a real Docker volume,
# so proxy sign-in state, cache and email-mcp state persist without any copying.
#
# Mounted by docker compose (deploy/vps/docker-compose.yaml):
#   /config/config.toml  email-mcp config with account passwords (read-only file on the host)
#   /data                volume: proxy state + XDG state/cache/data
# Env: EXTERNAL_URL, GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, GOOGLE_ALLOWED_USERS, PORT
set -eu
umask 077

DATA_DIR=/data/proxy-data
CONFIG_DIR="$XDG_CONFIG_HOME/email-mcp"

mkdir -p "$CONFIG_DIR" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$DATA_DIR"

# The host file is the source of truth; copy it to a writable place on every start
# (the server may rewrite its own copy, e.g. refreshed OAuth tokens).
# install, not cp: the host file is 0400, and cp would carry that mode over and then
# fail to overwrite its own read-only copy on the next start.
install -m 600 /config/config.toml "$CONFIG_DIR/config.toml"
[ -s "$CONFIG_DIR/config.toml" ] || { echo "[entrypoint] email-mcp config missing"; exit 1; }

exec mcp-auth-proxy \
  --listen ":${PORT:-8080}" \
  --no-auto-tls \
  --external-url "$EXTERNAL_URL" \
  --data-path "$DATA_DIR" \
  --http-streaming-only \
  -- node /app/dist/main.js stdio
