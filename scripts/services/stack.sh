#!/usr/bin/env bash
# stack.sh — one-command local Kamigotchi stack: anvil → world deploy → client,
# with anvil state snapshots and an optional kamigaze indexer.
#
# USAGE
#   scripts/services/stack.sh start [--redeploy]     bring up anvil + world + client
#                                                    (restores the state snapshot when one exists;
#                                                     --redeploy forces a fresh chain + deploy)
#   scripts/services/stack.sh stop                   stop everything this script started
#   scripts/services/stack.sh status                 health-check each resource
#   scripts/services/stack.sh smoke                  run the pool AMM smoke test on the live world
#   scripts/services/stack.sh snapshot save [name]   save the chain state (default name: base, the
#                                                    one `start` restores)
#   scripts/services/stack.sh snapshot restore <name>  restart the chain from a saved state
#   scripts/services/stack.sh snapshot <list|rm <name>|clear>
#   scripts/services/stack.sh checkpoint             mark the current state, in memory (instant)
#   scripts/services/stack.sh rollback               return to the last checkpoint (repeatable)
#   scripts/services/stack.sh upgrade <System[,System]>  redeploy systems into the running world
#   scripts/services/stack.sh watch                  live one-screen view of the chain (q to quit)
#   scripts/services/stack.sh kamigaze <up|down|status>
#                                                    all three kamigaze services + Postgres (needs
#                                                    Docker and the sibling ../kamigaze repo)
#   scripts/services/stack.sh kamigaze <indexer|snapshot|streamer> <up|down|logs>
#                                                    one kamigaze service ("indexer" alone still
#                                                    works as an alias for the ingestion service)
#   scripts/services/stack.sh fund <address> [eth]   set an address's local ETH balance (default 10)
#   scripts/services/stack.sh dev                    redeploy systems as you save them (Ctrl-C to stop)
#   scripts/services/stack.sh seed [owner] [--kamis n] [--musu n] [--register name --operator addr]
#                                                    give an account kamis and MUSU (defaults 5 and
#                                                    10000). no owner = every LOCAL_PLAYER_WALLET_n
#   scripts/services/stack.sh give <owner> [item] [amt]  distribute an item to a registered account
#   scripts/services/stack.sh roles                  who holds which auth role on the local world
#   scripts/services/stack.sh logs [service]         tail logs (anvil|deploy|upgrade|seed|client)
#
# Most are also runnable as `pnpm --filter services <start|stop|status|smoke|logs|...>`.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# snapshot_restore's decompressed temp file must not survive a mid-restore
# failure (set -e would skip its inline rm)
trap 'rm -f "$STATE/anvil-state.restore.json"' EXIT

##################
# ANVIL

start_anvil() {
  local load="${1:-}" # optional --load-state file
  if anvil_up; then
    ok "anvil already up at $RPC (block $(cast block-number --rpc-url "$RPC"))"
    return
  fi
  c "starting anvil${load:+ (restoring snapshot)}"
  # same flags as contracts' node:local. the fixed genesis timestamp applies
  # only to fresh chains — a restored chain must keep its own (later) clock or
  # time-dependent contracts (TWAP oracles, cooldowns) underflow.
  # --prune-history: keep the last 256 states (about 4 minutes) in memory and
  # write none to disk. Without it anvil spills old states into
  # ~/.foundry/anvil/tmp, about 70MB each, and a run of a few days filled 300GB.
  # Snapshots, checkpoints, block hashes and reads at recent blocks still work
  local args=(--chain-id 31337 -b 1 --base-fee 0 --gas-price 0 --gas-limit 10000000000 --prune-history 256)
  if [ -n "$load" ]; then args+=(--load-state "$load"); else args+=(--timestamp 1708214400); fi
  rm -f "$CHECKPOINT" # checkpoints live in the old process's memory
  anvil "${args[@]}" > "$LOGS/anvil.log" 2>&1 &
  save_pid anvil $!
  for _ in $(seq 1 60); do anvil_up && break; sleep 1; done
  anvil_up || { err "anvil did not come up — see $LOGS/anvil.log"; exit 1; }
  ok "anvil up at $RPC"
}

##################
# SNAPSHOT

snapshot_save() {
  local name="${1:-$BASE_SNAP}"
  [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { err "snapshot names use letters, digits, . _ -"; exit 1; }
  anvil_up || { err "anvil is down — nothing to snapshot"; exit 1; }
  world_up || { err "no world deployed — refusing to snapshot an empty chain"; exit 1; }
  c "saving anvil state snapshot '$name'"
  local block; block="$(cast block-number --rpc-url "$RPC")"
  # anvil_dumpState returns hex-encoded gzip JSON: decode the hex and keep the
  # gzip as is (--load-state wants the JSON, so restore gunzips it)
  curl -s -X POST -H 'content-type: application/json' "$RPC" \
      --data '{"jsonrpc":"2.0","id":1,"method":"anvil_dumpState","params":[]}' \
    | sed -e 's/^.*"result":"0x//' -e 's/".*$//' | xxd -r -p > "$(snap_file "$name")"
  gzip -t "$(snap_file "$name")" 2>/dev/null \
    || { err "anvil returned no usable state"; rm -f "$(snap_file "$name")"; exit 1; }
  # `start` = the world's deploy start block — where clients and indexers must
  # begin their event sync (the snapshot block would skip the init events,
  # which DO survive restore)
  local start; start="$(meta_get start || true)"
  echo "world=$(world_addr) start=${start:-0} block=$block saved=$(date '+%Y-%m-%d_%H:%M:%S')" > "$(snap_meta "$name")"
  ok "snapshot '$name' saved: $(du -h "$(snap_file "$name")" | cut -f1) at block $block"
}

snapshot_rm() {
  local name="${1:-}"
  [ -n "$name" ] || { err "usage: stack.sh snapshot rm <name>"; exit 1; }
  rm -f "$(snap_file "$name")" "$(snap_meta "$name")"; ok "snapshot '$name' removed"
}

snapshot_clear() { rm -f "$SNAPS"/*.json.gz "$SNAPS"/*.meta; ok "all snapshots cleared"; }

snapshot_list() {
  local f name found=0
  for f in "$SNAPS"/*.json.gz; do
    [ -f "$f" ] || continue
    found=1; name="$(basename "$f" .json.gz)"
    ok "snapshot $name: $(du -h "$f" | cut -f1), $(cat "$(snap_meta "$name")" 2>/dev/null)"
  done
  [ "$found" = 1 ] || warn "no snapshots saved (run: stack.sh snapshot save [name])"
}

# a saved state resumes at the time it was saved, and a chain behind the wall
# clock shows the client stale timers. move it forward to now (never backwards:
# time-dependent contracts underflow)
sync_clock() {
  local now chain
  now="$(date +%s)"
  chain="$(cast block latest --rpc-url "$RPC" -f timestamp 2>/dev/null || echo "$now")"
  if [ "$chain" -lt "$now" ]; then
    cast rpc evm_setNextBlockTimestamp "$now" --rpc-url "$RPC" >/dev/null
    ok "chain clock moved forward $(( now - chain ))s to now"
  fi
}

# boot anvil from a saved state and make it the running chain
snapshot_boot() {
  local name="$1" tmp="$STATE/anvil-state.restore.json"
  gunzip -c "$(snap_file "$name")" > "$tmp"
  start_anvil "$tmp"
  rm -f "$tmp"
  cp "$(snap_meta "$name")" "$CURRENT_META"
  set_world_addr "$(meta_get world)"
  world_up || { err "snapshot '$name' loaded but no world code — remove it with: stack.sh snapshot rm $name"; exit 1; }
  ok "world restored from snapshot '$name' ($(cat "$CURRENT_META"))"
  sync_clock
}

# roll the running stack back to a saved state
snapshot_restore() {
  local name="${1:-}"
  [ -n "$name" ] || { err "usage: stack.sh snapshot restore <name>"; exit 1; }
  [ -f "$(snap_file "$name")" ] || { err "no snapshot '$name'"; snapshot_list; exit 1; }
  kill_anvil; sleep 1
  snapshot_boot "$name"
  after_rewind
}

# the chain just moved backwards: anything that cached newer state is now wrong
after_rewind() {
  # the client takes the world from its URL, not .env.local, so a plain reload
  # can reconnect to the wrong world after a restore
  warn "an open local client restarts itself. if the world changed, reopen it at:"
  warn "  $CLIENT_URL/?worldAddress=$(world_addr)&initialBlockNumber=$(meta_get start || echo 0)"
  warn "the owner wallet keeps its own nonce: clear its activity data if it rejects transactions"
  if svc_pid_alive indexer; then
    warn "kamigaze indexed blocks that no longer exist — run: INDEXER_OVERRIDE=true stack.sh kamigaze indexer up (after: kamigaze indexer down)"
  fi
}

##################
# CHECKPOINT (in-memory, instant; lost when anvil stops)

cmd_checkpoint() {
  anvil_up || { err "anvil is down — run start first"; exit 1; }
  cast rpc evm_snapshot --rpc-url "$RPC" | tr -d '"' > "$CHECKPOINT"
  ok "checkpoint set at block $(cast block-number --rpc-url "$RPC")"
}

cmd_rollback() {
  anvil_up || { err "anvil is down — run start first"; exit 1; }
  [ -s "$CHECKPOINT" ] || { err "no checkpoint — run: stack.sh checkpoint"; exit 1; }
  local done_; done_="$(cast rpc evm_revert "$(cat "$CHECKPOINT")" --rpc-url "$RPC")"
  [ "$done_" = true ] || { err "anvil no longer has that checkpoint"; rm -f "$CHECKPOINT"; exit 1; }
  # anvil consumes a checkpoint when it reverts to it; take it again
  cast rpc evm_snapshot --rpc-url "$RPC" | tr -d '"' > "$CHECKPOINT"
  ok "rolled back to block $(cast block-number --rpc-url "$RPC")"
  sync_clock
  after_rewind
}

##################
# WORLD + CLIENT

deploy_world() {
  local redeploy="${1:-}"
  if world_up && [ "$redeploy" != "--redeploy" ]; then
    ok "world already deployed at $(world_addr) (use --redeploy to force)"
    return
  fi
  c "deploying world with $STACK_COMPILER (about a minute with solar, a few with solc)"
  # FOUNDRY_OFFLINE is set inside deploy:local — keeps forge from hanging on
  # network-based trace identification
  ( cd "$CONTRACTS" && pnpm "$(deploy_script)" ) > "$LOGS/deploy.log" 2>&1 \
    || { err "deploy failed — tail of $LOGS/deploy.log:"; tail -20 "$LOGS/deploy.log" >&2; exit 1; }
  local deployed start
  deployed="$(grep -oiE 'Deployed world at: 0x[0-9a-f]+' "$LOGS/deploy.log" | tail -1 | grep -oiE '0x[0-9a-f]+')"
  [ -n "$deployed" ] || { err "deploy log names no world — see $LOGS/deploy.log"; exit 1; }
  start="$(grep -oE 'Start block: [0-9]+' "$LOGS/deploy.log" | tail -1 | grep -oE '[0-9]+' || true)"
  local prev; prev="$(world_addr)"
  if [ "$(echo "$deployed" | tr 'A-F' 'a-f')" != "$(echo "$prev" | tr 'A-F' 'a-f')" ]; then
    warn "world address: ${prev:-unset} → $deployed (updating both .env.local files)"
    set_world_addr "$deployed"
  fi
  world_up || { err "deploy finished but no code at $(world_addr)"; exit 1; }
  echo "world=$deployed start=${start:-0}" > "$CURRENT_META"
  ok "world deployed at $(world_addr)"
  DID_FRESH_DEPLOY=1 # a fresh chain wiped all balances — cmd_start offers a re-fund
  seed_env_wallets
  snapshot_save
}

start_client() {
  if client_up; then
    ok "client already up at $CLIENT_URL"
    return
  fi
  if [ -n "$(client_pid)" ]; then
    err "port $CLIENT_PORT is held by another process (pid $(client_pid)), not this checkout's client"
    err "stop it and rerun. another port (CLIENT_PORT=3001) serves the page, but Privy only"
    err "allows the origins on its app's list (localhost:3000), so login never appears there"
    exit 1
  fi
  c "starting client (vite, local mode, port $CLIENT_PORT)"
  # dev:local with the port made configurable
  ( cd "$CLIENT" && pnpm exec vite --force --port "$CLIENT_PORT" --strictPort --mode development ) > "$LOGS/client.log" 2>&1 &
  save_pid client $!
  for _ in $(seq 1 60); do client_up && break; sleep 1; done
  client_up || { err "client did not come up — see $LOGS/client.log"; exit 1; }
  echo "$CLIENT_PORT" > "$STATE/client.port"
  ok "client up at $CLIENT_URL"
}

##################
# KAMIGAZE (the indexer — one repo, three services)
#   indexer:  chain → Postgres ingestion
#   snapshot: serves client bootstrap state from Postgres (grpc :50051, grpc-web :8080)
#   streamer: serves live event stream (grpc :50061, grpc-web :50062)

KAMIGAZE_SVCS=(indexer snapshot streamer)
SNAPSHOT_HTTP_PORT=8080 # cmd/snapshot defaults its http port to :80 (privileged)
STREAMER_GRPC_PORT=50061 # its grpc-web port is grpc+1 (50062)

svc_pid_alive() { [ -f "$PIDS/kamigaze-$1.pid" ] && kill -0 "$(cat "$PIDS/kamigaze-$1.pid")" 2>/dev/null; }

# start the Docker daemon if it isn't running (macOS: Docker Desktop)
ensure_docker() {
  docker_up && return
  if [ "$(uname)" = "Darwin" ] && [ -d /Applications/Docker.app ]; then
    c "starting Docker Desktop"
    open -a Docker
    for _ in $(seq 1 90); do docker_up && { ok "Docker up"; return; }; sleep 2; done
  fi
  err "Docker is not running (and could not be started) — kamigaze needs it for Postgres"
  exit 1
}

# postgres + one-time schema — shared prerequisite for all three services
kamigaze_db_ensure() {
  [ -d "$KAMIGAZE" ] || { err "kamigaze repo not found at $KAMIGAZE"; exit 1; }
  ensure_docker

  if kamigaze_db_up; then
    ok "kamigaze_db already running"
  else
    c "starting kamigaze Postgres"
    ( cd "$KAMIGAZE" && make start-db ) > "$LOGS/kamigaze-db.log" 2>&1
    # require a real query, not just pg_isready — on a fresh data dir postgres
    # initdb's then restarts, and pg_isready passes during the transient window
    for _ in $(seq 1 30); do
      docker exec kamigaze_db psql -U kami -d dev -qc 'select 1' >/dev/null 2>&1 && break; sleep 1
    done
    docker exec kamigaze_db psql -U kami -d dev -qc 'select 1' >/dev/null 2>&1 \
      || { err "kamigaze_db not ready — see $LOGS/kamigaze-db.log"; exit 1; }
    ok "kamigaze_db up"
  fi

  # schema via goose migrations (kamigaze v1.3+). idempotent — runs every
  # bring-up and no-ops when the db is current
  local goose_bin="${GOOSE_BIN:-$(go env GOPATH)/bin/goose}"
  command -v "$goose_bin" >/dev/null 2>&1 || goose_bin="$(command -v goose || true)"
  [ -n "$goose_bin" ] && [ -x "$goose_bin" ] \
    || { err "goose not found — install: go install github.com/pressly/goose/v3/cmd/goose@latest"; exit 1; }
  c "applying kamigaze migrations"
  ( cd "$KAMIGAZE" \
      && GOOSE_DRIVER=postgres GOOSE_DBSTRING="$(kamigaze_conn_str)" \
         "$goose_bin" -dir sql/migrations up ) >> "$LOGS/kamigaze-db.log" 2>&1 \
    && ok "migrations current" \
    || { err "goose migrations failed — see $LOGS/kamigaze-db.log"; exit 1; }
}

# compose a db connection string aimed at the host-visible postgres, with
# credentials sourced from kamigaze's own .env.local. exported CONN_STRs beat
# the file's (which point at the docker-network hostname and may predate the
# .dist template — e.g. missing DB_RO_CONN_STR entirely)
kamigaze_conn_str() {
  ( . "$KAMIGAZE/.env.local" 2>/dev/null; \
    printf 'host=127.0.0.1 port=%s user=%s password=%s dbname=%s sslmode=disable connect_timeout=10' \
      "${DB_PORT:-5432}" "${DB_USER:-kami}" "${DB_PWD:-}" "${DB_NAME:-dev}" )
}

# run one kamigaze service on the host. exported vars beat .env.local
# (godotenv doesn't override), so we point each at the local chain and the
# host-visible db without touching kamigaze's config
kamigaze_svc_up() {
  local svc="$1"
  kamigaze_db_ensure
  if svc_pid_alive "$svc"; then
    ok "kamigaze $svc already running (pid $(cat "$PIDS/kamigaze-$svc.pid"))"
    return
  fi

  local start emitter=""
  start="$(meta_get start || echo 0)"
  anvil_up && emitter="$(cast call "$(world_addr)" '_emitter()(address)' --rpc-url "$RPC" 2>/dev/null || true)"

  local cmdargs=()
  case "$svc" in
    indexer)
      anvil_up && world_up || { err "anvil/world not up — run start first"; exit 1; }
      # INDEXER_OVERRIDE=true forces reprocessing from the start block,
      # ignoring the db's last-seen block (one-shot repair)
      cmdargs=(./cmd/indexer/main.go -mode dev -is-primary-indexer true
        -world-address "$(world_addr)" -emitter-addresses "$emitter"
        -starting-block "${start:-0}" -override-db-block "${INDEXER_OVERRIDE:-false}") ;;
    snapshot)
      cmdargs=(./cmd/snapshot/main.go -mode dev -port 50051 -http-port "$SNAPSHOT_HTTP_PORT") ;;
    streamer)
      anvil_up || { err "anvil not up — run start first"; exit 1; }
      cmdargs=(./cmd/streamer/main.go -mode dev -port "$STREAMER_GRPC_PORT" -http-port "$((STREAMER_GRPC_PORT + 1))" -world-address "$(world_addr)") ;;
    *) err "unknown kamigaze service: $svc"; exit 1 ;;
  esac

  c "starting kamigaze $svc"
  local log="$LOGS/kamigaze-$svc.log"
  local logmark; logmark="$(wc -l < "$log" 2>/dev/null || echo 0)"
  local conn; conn="$(kamigaze_conn_str)"
  (
    cd "$KAMIGAZE" \
      && DB_HOST=127.0.0.1 DB_RO_HOST=127.0.0.1 \
         DB_CONN_STR="$conn" DB_RO_CONN_STR="$conn" \
         LOCAL_DB_CONN_STR="$conn" LOCAL_DB_RO_CONN_STR="$conn" \
         EMITTER_ADDRESS="$emitter" \
         RPC_HTTP_PROVIDER="http://127.0.0.1:8545" RPC_WS_PROVIDER="ws://127.0.0.1:8545" \
         go run "${cmdargs[@]}"
  ) >> "$log" 2>&1 &
  save_pid "kamigaze-$svc" $!
  # `go run` compiles first, so wait for the app to actually boot before judging
  for _ in $(seq 1 45); do
    svc_pid_alive "$svc" || break
    tail -n +"$((logmark + 1))" "$log" 2>/dev/null | grep -qiE 'configuration loaded|listening|server' && break
    sleep 2
  done
  sleep 3
  svc_pid_alive "$svc" || { err "kamigaze $svc exited — tail of $log:"; tail -10 "$log" >&2; exit 1; }
  ok "kamigaze $svc up (pid $(cat "$PIDS/kamigaze-$svc.pid"), log $log)"
}

kamigaze_svc_down() {
  local svc="$1"
  stop_pid "kamigaze-$svc" || true
  stop_pid "$svc" || true # legacy pid name from before the split
  pkill -f "go run ./cmd/$svc/main.go" 2>/dev/null || true
  # `go run` children are compiled temp binaries whose cmdline doesn't match
  # the pkill pattern — reap survivors by their listen ports
  local ports=() p pid
  case "$svc" in
    snapshot) ports=(50051 "$SNAPSHOT_HTTP_PORT") ;;
    streamer) ports=("$STREAMER_GRPC_PORT" "$((STREAMER_GRPC_PORT + 1))") ;;
  esac
  for p in "${ports[@]:-}"; do # :- guards bash 3.2's set -u on empty arrays
    [ -n "$p" ] || continue
    pid="$(lsof -nP -iTCP:"$p" -sTCP:LISTEN -t 2>/dev/null | head -1 || true)"
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
}

kamigaze_up() { local s; for s in "${KAMIGAZE_SVCS[@]}"; do kamigaze_svc_up "$s"; done; }

kamigaze_down() {
  local s; for s in "${KAMIGAZE_SVCS[@]}"; do kamigaze_svc_down "$s"; done
  if kamigaze_db_up; then
    # not `make stop-db` — kamigaze's target runs `docker compose down db`,
    # which modern compose rejects (services arg unsupported for `down`)
    docker stop kamigaze_db >/dev/null 2>&1 && ok "kamigaze_db stopped" \
      || warn "could not stop kamigaze_db"
  fi
}

kamigaze_status() {
  if kamigaze_db_up; then ok "kamigaze_db: up"; else err "kamigaze_db: down"; fi
  local s
  for s in "${KAMIGAZE_SVCS[@]}"; do
    if svc_pid_alive "$s"; then ok "kamigaze $s: up (pid $(cat "$PIDS/kamigaze-$s.pid"))"
    else err "kamigaze $s: down"; fi
  done
}

##################
# COMMANDS

cmd_start() {
  local redeploy="${1:-}"
  if [ "$redeploy" = "--redeploy" ] && anvil_up; then
    c "redeploy requested — recycling the running chain"
    kill_anvil
    sleep 1
  fi
  if ! anvil_up && [ -f "$(snap_file "$BASE_SNAP")" ] && [ "$redeploy" != "--redeploy" ]; then
    snapshot_boot "$BASE_SNAP"
  else
    start_anvil
    deploy_world "$redeploy"
  fi
  start_client
  # the client boots via kamigaze's snapshot service when its env points there;
  # warn if it's configured but the services aren't running
  if grep -q 'VITE_LOCAL_KAMIGAZE_URL' "$CLIENT/.env.local" 2>/dev/null && ! svc_pid_alive snapshot; then
    warn "client .env.local points at kamigaze but it isn't running — run: stack.sh kamigaze up"
  fi
  local start; start="$(meta_get start || echo 0)"
  echo
  c "stack is up:"
  echo "  ${BOLD}$CLIENT_URL/?worldAddress=$(world_addr)&initialBlockNumber=${start:-0}${RESET}"

  # a fresh chain reset every wallet balance — offer a re-fund when interactive
  # (skipped when LOCAL_PLAYER_WALLET is set: the deploy already funded it)
  if [ "${DID_FRESH_DEPLOY:-0}" = 1 ] && [ -t 0 ] && [ -z "$(local_player_wallets)" ]; then
    local fundaddr
    read -r -p "$(printf '%s▸ fresh chain — address to fund with 10 ETH (enter to skip): %s' "$CYAN" "$RESET")" fundaddr
    if [ -n "$fundaddr" ]; then cmd_fund "$fundaddr"; fi
  fi
}

cmd_stop() {
  stop_pid client || warn "no client pid recorded"
  # the recorded pid is the pnpm wrapper; kill the vite listener by port
  # (only when it is this checkout's: another worktree may hold the port)
  if client_is_ours; then kill "$(client_pid)" 2>/dev/null || true; fi
  kamigaze_down
  stop_pid anvil || warn "no anvil pid recorded"
  kill_anvil
}

# recorded pids go stale across script invocations — the port is the truth
kill_anvil() {
  local pid; pid="$(lsof -nP -iTCP:8545 -sTCP:LISTEN -t 2>/dev/null | head -1 || true)"
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null && ok "stopped anvil (pid $pid)" || warn "could not stop anvil (pid $pid)"
  fi
  rm -f "$PIDS/anvil.pid"
}

cmd_status() {
  if anvil_up; then ok "anvil: up (block $(cast block-number --rpc-url "$RPC"))"; else err "anvil: down"; fi
  if world_up; then ok "world: deployed at $(world_addr)"; else err "world: no code at $(a="$(world_addr)"; echo "${a:-(no address set)}")"; fi
  if client_up; then ok "client: up at $CLIENT_URL"; else err "client: down"; fi
  snapshot_list
  [ -d "$KAMIGAZE" ] && kamigaze_status
}

cmd_smoke() {
  anvil_up || { err "anvil is down — run start first"; exit 1; }
  world_up || { err "no world deployed — run start first"; exit 1; }
  SMOKE_OWNER_KEY="$ANVIL1" SMOKE_OPERATOR_KEY="$ANVIL2" bash "$SCRIPTS_DIR/ops/pool-smoke.sh"
}

cmd_logs() {
  local svc="${1:-}"
  if [ -n "$svc" ]; then tail -f "$LOGS/$svc.log"; else tail -f "$LOGS"/*.log; fi
}

# the reason an upgrade failed: the compiler's diagnostics, else forge's error.
# never the "Command failed" line, which carries the deployer key
upgrade_error() {
  local log="$LOGS/upgrade.log" out
  out="$(awk '/Compiler run failed:/{p=1;next} /^Error: Command failed/{exit} p' "$log" | sed '/^[[:space:]]*$/d' | head -40)"
  [ -n "$out" ] || out="$(grep -E '^(stderr: )?Error: |revert' "$log" | grep -v 'Command failed' | head -5)"
  printf '%s\n' "$out"
}

# redeploy systems into the running world (the deployer re-registers them)
cmd_upgrade() {
  local systems="${1:-}"
  [ -n "$systems" ] || { err "usage: stack.sh upgrade <System[,System...]>"; exit 1; }
  anvil_up && world_up || { err "anvil/world not up — run start first"; exit 1; }
  c "redeploying $systems with $STACK_COMPILER"
  ( cd "$CONTRACTS" && pnpm "$(deploy_script)" --partial --systems "$systems" ) > "$LOGS/upgrade.log" 2>&1 \
    || { err "upgrade failed, nothing was sent to the chain (full log: $LOGS/upgrade.log)"; upgrade_error >&2; exit 1; }
  ok "upgraded $systems (log $LOGS/upgrade.log)"
}

# give items to a registered account by owner address (admin distribution)
cmd_give() {
  local owner="${1:-}" item="${2:-1}" amt="${3:-10000}"
  [ -n "$owner" ] || { err "usage: stack.sh give <owner-address> [itemIndex, default 1=MUSU] [amt, default 10000]"; exit 1; }
  anvil_up && world_up || { err "anvil/world not up — run start first"; exit 1; }
  ( cd "$CONTRACTS" && . ./.env.local && FOUNDRY_OFFLINE=true forge script \
      deployment/contracts/GiveItems.s.sol:GiveItems --broadcast --start-fresh --fork-url "$RPC" \
      --priority-gas-price=0 --with-gas-price=0 --skip test \
      --sig 'run(uint256,address,address,uint32,uint256)' \
      "$PRIV_KEY" "$WORLD" "$owner" "$item" "$amt" ) 2>&1 \
    | grep -E 'gave item|Error|revert' || true
}

# give accounts their starting kit. accounts must exist (register in the
# client), unless --register creates one
cmd_seed() {
  local owners=() kamis="${SEED_KAMIS:-5}" musu="${SEED_MUSU:-10000}" name="" operator=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --kamis) kamis="$2"; shift ;;
      --musu) musu="$2"; shift ;;
      --register) name="$2"; shift ;;
      --operator) operator="$2"; shift ;;
      0x*) owners+=("$1") ;;
      "") ;;
      *) err "seed: unknown argument $1"; exit 1 ;;
    esac
    shift
  done
  anvil_up && world_up || { err "anvil/world not up — run start first"; exit 1; }
  if [ ${#owners[@]} -eq 0 ]; then
    while IFS= read -r w; do [ -n "$w" ] && owners+=("$w"); done < <(local_player_wallets)
  fi
  [ ${#owners[@]} -gt 0 ] \
    || { err "no wallet given and no LOCAL_PLAYER_WALLET_1..3 in contracts/.env.local"; exit 1; }
  [ -z "$name" ] || [ ${#owners[@]} -eq 1 ] || { err "--register names one account: pass a single owner"; exit 1; }
  # the client only recognises an account whose operator is the key it holds, so
  # an account is created only when that operator is known
  [ -z "$name" ] || [ -n "$operator" ] \
    || { err "--register needs --operator <address>: the client's operator for that owner"; exit 1; }
  [ -z "$operator" ] || [ -n "$name" ] || { err "--operator only applies with --register <name>"; exit 1; }

  local owner use
  [ "$STACK_COMPILER" = solar ] && use=(--use solar --out out-solar --cache-path cache-solar) || use=()
  for owner in "${owners[@]}"; do
    ( cd "$CONTRACTS" && . ./.env.local && FOUNDRY_OFFLINE=true forge script \
        deployment/contracts/SeedPlayer.s.sol:SeedPlayer --broadcast --start-fresh --fork-url "$RPC" \
        --priority-gas-price=0 --with-gas-price=0 --skip test ${use[@]+"${use[@]}"} \
        --sig 'run(uint256,address,address,address,string,uint256,uint256)' \
        "$PRIV_KEY" "$WORLD" "$owner" "${operator:-$owner}" "$name" "$kamis" "$musu" ) > "$LOGS/seed.log" 2>&1 \
      || { err "seed failed for $owner — tail of $LOGS/seed.log:"; grep -E 'Error|revert' "$LOGS/seed.log" | tail -5 >&2; exit 1; }
    grep -E '^ *(seeded 0x|skipped 0x|created account )' "$LOGS/seed.log" | sed 's/^ *//' | while IFS= read -r line; do ok "$line"; done
  done
}

# fresh world: a LOCAL_PLAYER_WALLET_n that also has a LOCAL_PLAYER_OPERATOR_n gets
# an account and the starting kit, so the base snapshot is playable. an owner
# without an operator is only funded (by the deploy) and registers in the client
seed_env_wallets() {
  local i owner operator
  for i in 1 2 3; do
    read -r owner operator <<< "$(local_player_pair "$i")"
    [ -n "$owner" ] || continue
    if [ -n "$operator" ]; then
      cmd_seed "$owner" --register "${SEED_NAME_PREFIX:-player}$i" --operator "$operator"
    else
      ok "LOCAL_PLAYER_WALLET_$i funded only (no LOCAL_PLAYER_OPERATOR_$i): register in the client, then: stack.sh seed"
    fi
  done
}

# fund an address with local ETH (anvil_setBalance: instant, no sender needed)
cmd_fund() {
  local addr="${1:-}" eth="${2:-10}"
  [ -n "$addr" ] || { err "usage: stack.sh fund <address> [eth-amount, default 10]"; exit 1; }
  anvil_up || { err "anvil is down — run start first"; exit 1; }
  local wei; wei="$(cast to-wei "$eth" eth)"
  cast rpc anvil_setBalance "$addr" "$(cast to-hex "$wei")" --rpc-url "$RPC" >/dev/null
  ok "$addr balance set to $(cast from-wei "$(cast balance "$addr" --rpc-url "$RPC")") ETH"
}

case "${1:-}" in
  start)    cmd_start "${2:-}" ;;
  stop)     cmd_stop ;;
  status)   cmd_status ;;
  smoke)    cmd_smoke ;;
  snapshot) case "${2:-}" in
              save) snapshot_save "${3:-}" ;; restore) snapshot_restore "${3:-}" ;;
              rm) snapshot_rm "${3:-}" ;; clear) snapshot_clear ;; *) snapshot_list ;;
            esac ;;
  kamigaze) case "${2:-}" in
              up) kamigaze_up ;; down) kamigaze_down ;;
              indexer|snapshot|streamer)
                case "${3:-}" in
                  up) kamigaze_svc_up "$2" ;; down) kamigaze_svc_down "$2" ;;
                  logs) cmd_logs "kamigaze-$2" ;; *) kamigaze_status ;;
                esac ;;
              *) kamigaze_status ;;
            esac ;;
  # legacy alias for the ingestion service
  indexer)  case "${2:-}" in
              up) kamigaze_svc_up indexer ;; down) kamigaze_svc_down indexer ;;
              logs) cmd_logs kamigaze-indexer ;; *) kamigaze_status ;;
            esac ;;
  dev)        anvil_up && world_up || { err "anvil/world not up — run start first"; exit 1; }
              STACK_OUT="$CONTRACTS/$([ "$STACK_COMPILER" = solar ] && echo out-solar || echo out)" \
                exec node "$DEV_DIR/dev.cjs" ;;
  watch)      RPC="$RPC" STATE="$STATE" exec node "$DEV_DIR/watch.cjs" ;;
  checkpoint) cmd_checkpoint ;;
  rollback)   cmd_rollback ;;
  upgrade)    cmd_upgrade "${2:-}" ;;
  seed)     shift; cmd_seed "$@" ;;
  fund)     cmd_fund "${2:-}" "${3:-}" ;;
  give)     cmd_give "${2:-}" "${3:-}" "${4:-}" ;;
  roles)    bash "$SCRIPTS_DIR/ops/auth-roles.sh" local ;;
  logs)     cmd_logs "${2:-}" ;;
  *) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
