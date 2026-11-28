#!/usr/bin/env bash
# lib.sh — shared paths, config, and helpers for the local dev scripts.
#
# SOURCE this (do not execute). Every
# path resolves relative to this file's location so the scripts work
# regardless of the caller's cwd.

DEV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$DEV_DIR/.." && pwd)"
KAMIGOTCHI="$(cd "$SCRIPTS_DIR/.." && pwd)"
KAMIGAZE="$(cd "$KAMIGOTCHI/.." && pwd)/kamigaze"
CONTRACTS="$KAMIGOTCHI/packages/contracts"
CLIENT="$KAMIGOTCHI/packages/client"
STATE="$KAMIGOTCHI/.local-stack"
LOGS="$STATE/logs"
PIDS="$STATE/pids"
# named anvil state snapshots; "base" is the post-deploy one `start` restores
SNAPS="$STATE/snapshots"
BASE_SNAP=base
# the running chain's world + deploy start block ("world=<addr> start=<n> ...")
CURRENT_META="$STATE/current.meta"
CHECKPOINT="$STATE/checkpoint"
mkdir -p "$LOGS" "$PIDS" "$SNAPS"
snap_file() { printf '%s/%s.json.gz' "$SNAPS" "$1"; }
snap_meta() { printf '%s/%s.meta' "$SNAPS" "$1"; }
# layout from before snapshots had names
if [ -f "$STATE/anvil-state.json.gz" ]; then
  mv "$STATE/anvil-state.json.gz" "$(snap_file "$BASE_SNAP")"
  [ -f "$STATE/snapshot.meta" ] && mv "$STATE/snapshot.meta" "$(snap_meta "$BASE_SNAP")"
fi

# local deploys compile with Solar when it is installed (about 4x faster end to
# end); STACK_COMPILER=solc forces the compiler that test and prod deploys use
STACK_COMPILER="${STACK_COMPILER:-solar}"
command -v solar >/dev/null 2>&1 || STACK_COMPILER=solc
deploy_script() { if [ "$STACK_COMPILER" = solar ]; then echo deploy:local:solar; else echo deploy:local; fi; }

RPC="${RPC:-http://127.0.0.1:8545}"
# the port the client was started on is remembered for the later commands.
# 3000 is the one Privy's allowed-origins list has: on any other port the page
# loads but login (and so account creation) never appears
CLIENT_PORT="${CLIENT_PORT:-$(cat "$STATE/client.port" 2>/dev/null || echo 3000)}"
CLIENT_URL="http://localhost:$CLIENT_PORT"

# canonical anvil dev keys (single source, shared with the ops scripts)
# shellcheck disable=SC1091
. "$DEV_DIR/anvil-keys.sh"

# color vars, gated on a tty; empty when piped
if [ -t 1 ]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
  YELLOW=$'\033[33m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; CYAN=""; RESET=""
fi
c()   { printf '%s▸ %s%s\n'   "$CYAN"  "$*" "$RESET"; }
ok()  { printf '%s  ✓ %s%s\n' "$GREEN" "$*" "$RESET"; }
warn(){ printf '%s  ~ %s%s\n' "$YELLOW" "$*" "$RESET"; }
err() { printf '%s  ✗ %s%s\n' "$RED"   "$*" "$RESET" >&2; }

world_addr() { (. "$CONTRACTS/.env.local" 2>/dev/null && printf '%s' "${WORLD:-}"); }
# point the gitignored local env files at a world. the address moves whenever a
# deploy adds or removes a contract ahead of the World, so nothing hardcodes it
set_world_addr() {
  local addr="$1" f
  for f in "$CONTRACTS/.env.local:WORLD" "$CLIENT/.env.local:VITE_WORLD_ADDRESS"; do
    local file="${f%%:*}" key="${f##*:}"
    [ -f "$file" ] || continue
    if grep -q "^$key=" "$file"; then
      sed -i.bak -E "s|^$key=.*|$key=\"$addr\"|" "$file" && rm -f "$file.bak"
    else
      printf '%s="%s"\n' "$key" "$addr" >> "$file"
    fi
  done
}
# the dev wallets in contracts/.env.local, one per line: LOCAL_PLAYER_WALLET_1..3
# (unset ones skipped), plus the older LOCAL_PLAYER_WALLET list
local_player_wallets() {
  ( . "$CONTRACTS/.env.local"
    printf '%s\n' "${LOCAL_PLAYER_WALLET_1:-}" "${LOCAL_PLAYER_WALLET_2:-}" "${LOCAL_PLAYER_WALLET_3:-}" \
      $(printf '%s' "${LOCAL_PLAYER_WALLET:-}" | tr ',' ' ') ) | grep -E '^0x' || true
}
# "owner operator" for LOCAL_PLAYER_WALLET_<n> / LOCAL_PLAYER_OPERATOR_<n>; either may be empty
local_player_pair() {
  ( . "$CONTRACTS/.env.local"
    local o="LOCAL_PLAYER_WALLET_$1" p="LOCAL_PLAYER_OPERATOR_$1"
    printf '%s %s' "${!o:-}" "${!p:-}" )
}
anvil_up()   { cast block-number --rpc-url "$RPC" >/dev/null 2>&1; }
# pid listening on the client port, and whether it is this checkout's vite
client_pid() { lsof -nP -iTCP:"$CLIENT_PORT" -sTCP:LISTEN -t 2>/dev/null | head -1 || true; }
client_is_ours() {
  local pid; pid="$(client_pid)"
  [ -n "$pid" ] && [ "$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" = "$CLIENT" ]
}
client_up()  { client_is_ours && curl -sf -o /dev/null "$CLIENT_URL" 2>/dev/null; }
# true only when there is code at the recorded world address. an unset address
# or a failed lookup counts as "no world", so a first start deploys one
world_up() {
  local addr code
  addr="$(world_addr)"
  [[ "$addr" =~ ^0x[0-9a-fA-F]{40}$ ]] || return 1
  code="$(cast code "$addr" --rpc-url "$RPC" 2>/dev/null)" || return 1
  [ -n "$code" ] && [ "$code" != "0x" ]
}
docker_up()  { docker info >/dev/null 2>&1; }
kamigaze_db_up() { docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^kamigaze_db$'; }

# meta files store "world=<addr> start=<n> block=<n> saved=<date>".
# meta_get <key> [file], default: the running chain's
meta_get() { grep -oE "$1=[^ ]+" "${2:-$CURRENT_META}" 2>/dev/null | cut -d= -f2; }

# record/reap background service pids ($1 = service name)
save_pid()  { echo "$2" > "$PIDS/$1.pid"; }
stop_pid()  {
  local f="$PIDS/$1.pid"
  [ -f "$f" ] || return 1
  local pid; pid="$(cat "$f")"
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    ok "stopped $1 (pid $pid)"
  fi
  rm -f "$f"
}
