# `scripts/services/` — local Kamigotchi stack

One-command bring-up of the local dev stack. **Looking for what to type? See
[`RUNBOOK.md`](RUNBOOK.md).** This page explains how the stack works.

 Run via `pnpm --filter services <script>` from the
repo root, or invoke `stack.sh` directly.

| Command | What it does |
| --- | --- |
| `pnpm --filter services start` | Bring up the stack: anvil → world → client. Restores the `base` snapshot when one exists (a few seconds); otherwise deploys fresh (about 1.5 minutes with Solar) and saves `base`. Reuses anything already running. |
| `pnpm --filter services start:fresh` | Force a fresh chain + redeploy (ignores the snapshot, saves a new one after). |
| `pnpm --filter services status` | Health-check anvil / world / client / snapshot / kamigaze. |
| `pnpm --filter services smoke` | Run the pool AMM smoke test (`deployment/contracts/PoolSmoke.s.sol`) against the live world. |
| `pnpm --filter services snapshot [name]` | Save the chain state under a name (default `base`). |
| `pnpm --filter services snapshot:restore <name>` | Restart the chain from a saved state. |
| `pnpm --filter services snapshot:list` / `snapshot:clear` | List / delete all snapshots (`stack.sh snapshot rm <name>` deletes one). |
| `pnpm --filter services checkpoint` / `rollback` | Mark the current state in memory, and return to it. Instant and repeatable. |
| `pnpm --filter services upgrade <System[,System]>` | Redeploy systems into the running world (about 4 seconds with Solar, 20 with solc). |
| `pnpm --filter services watch` | Live one-screen view of the chain: block, mining mode, clock drift, activity strip, recent transactions by system name. `q` quits. |
| `pnpm --filter services dev` | Watch `packages/contracts/src` and redeploy on save: a system redeploys itself, a library redeploys every system that imports it. A save that doesn't compile changes nothing and prints the compiler's error. When a system's interface changes, its ABI in `packages/client/abi` is updated too. |
| `pnpm --filter services seed [owner] [--kamis n] [--musu n] [--register name --operator addr]` | Give an account kamis and MUSU (defaults 5 and 10000, or `SEED_KAMIS` / `SEED_MUSU`). With no owner, every `LOCAL_PLAYER_WALLET_n`. |
| `pnpm --filter services kamigaze` / `kamigaze:down` | Start / stop all three kamigaze services + Postgres (needs Docker + the sibling `../kamigaze` repo). |
| `pnpm --filter services indexer` / `indexer:down` | Just the kamigaze ingestion service (legacy alias). |
| `pnpm --filter services stop` | Stop everything this script started (client, indexer, db, anvil). |
| `pnpm --filter services logs [svc]` | Tail logs (`anvil` \| `deploy` \| `client` \| `indexer`). |

## Dependency graph

```
anvil (:8545)
 ├─ deploy world (pnpm -F contracts deploy:local, FOUNDRY_OFFLINE=true)
 │   ├─ snapshot (.local-stack/snapshots/base.json.gz — auto-saved post-deploy)
 │   └─ client (vite :3000, development mode + .env.local)
 │       → http://localhost:3000/?worldAddress=<world>&initialBlockNumber=<block>
 └─ kamigaze (go, sibling repo — three services)     [optional]
     ├─ kamigaze_db (Docker Postgres :5432)
     ├─ indexer   chain → Postgres ingestion
     ├─ snapshot  client bootstrap state (grpc :50051, grpc-web :8080)
     └─ streamer  live event stream (grpc :50061, grpc-web :50062)
```

With kamigaze up and `VITE_LOCAL_KAMIGAZE_URL` / `VITE_LOCAL_KAMIGAZE_STREAM_URL`
in the client's `.env.local` (pointing at :8080 / :50062), the client boots from
the snapshot service in seconds instead of replaying every event from the node.
Remove those keys to fall back to full replay.

These are deliberately **local-only** keys, distinct from the `VITE_KAMIGAZE_URL`
used by prod/test builds: vite loads `.env` in every mode, so reusing that key
would silently point a local client at the prod indexer, and "remove to replay"
could never reach `undefined`.

The client has to be on port 3000: Privy only allows the origins on its app's
list, so on another port (`CLIENT_PORT`) the page loads but login never appears.
If another checkout's client holds 3000, stop it first.

State, logs, pids, and the snapshot live in `.local-stack/` at the repo root
(gitignored).

## Snapshots, checkpoints and upgrades

Three ways to avoid a redeploy, fastest first:

- **`checkpoint` / `rollback`** uses anvil's in-memory `evm_snapshot`. Both are
  instant. `rollback` returns to the last checkpoint as often as you like. The
  checkpoint is lost when anvil stops.
- **`upgrade <System>`** compiles and redeploys just those systems and registers
  them in the running world. State is kept. forge simulates the whole upgrade
  first, so a compile error or a revert sends nothing. **`dev`** does this on
  every save. A system with its own storage
  (`TokenPortalSystem`) comes back empty, as on any redeploy.
- **`snapshot save [name]` / `snapshot restore <name>`** writes the whole chain
  to `.local-stack/snapshots/<name>.json.gz` (about 150MB and 30 seconds for a
  fresh world) and restarts anvil from it. `start` saves `base` after every
  fresh deploy and restores it when anvil is down.

After a `rollback` or `restore` the chain has moved backwards. An open local
client notices and restarts itself, and on a local chain it never reuses its
cached state, so its operator nonce and game state are always re-read. The owner
wallet (MetaMask and the like) keeps its own nonce: clear its activity data if it
rejects transactions.
A running kamigaze indexer has to re-backfill (`INDEXER_OVERRIDE=true`).

The restore boots anvil **without** the fixed `--timestamp` — a restored chain
must keep its own clock or time-dependent contracts (TWAP oracles, cooldowns)
underflow.

## Compiler

Local deploys compile with Solar when `solar` is on the PATH (Foundry 1.9.0+).
`STACK_COMPILER=solc stack.sh start --redeploy` uses solc 0.8.28, the compiler
test and prod deploys use; a fresh deploy then takes about 2.5 minutes.

## kamigaze indexer

Targets kamigaze **v1.3+** (post schema-restructure). Bring-up handles the
one-time setup automatically: starts Docker Desktop if needed, brings up the
plv8 Postgres container (`make start-db`, which reads `.env.dev`/`.env.test` —
created from your old `.env.local` if kamigaze's repo lacks them), applies
goose migrations on every run (idempotent; needs
`go install github.com/pressly/goose/v3/cmd/goose@latest`), then runs each
service via `go run ./cmd/<svc> -mode dev` pointed at the local chain. The
indexer runs with `-is-primary-indexer true` (a secondary just sleeps).

Exported env overrides kamigaze's `.env.local` (godotenv doesn't clobber
existing vars), so no `/etc/hosts` alias or config edits are needed:
`DB_HOST=127.0.0.1`, `RPC_HTTP_PROVIDER`/`RPC_WS_PROVIDER` → local anvil, and
`EMITTER_ADDRESS` read live from the world contract (`_emitter()`). The
starting block comes from the snapshot meta's `start` (the world's deploy
block — snapshot-restored chains keep their historical logs, so backfill
works). `INDEXER_OVERRIDE=true stack.sh indexer up` forces a re-backfill,
ignoring the db's last-seen block.

Known kamigaze quirks surfaced by the schema deploy (non-blocking): 
`900_VIEW_Accounts.sql` and `902_VIEW_Kamis.sql` reference `events.values_*`
tables the indexer only creates at runtime, so those two views fail on a
fresh db — rerun them after the first backfill if you need them.

## Notes

- `FOUNDRY_OFFLINE=true` is baked into `deploy:local` — without it forge hangs
  for many minutes after simulation doing network-based trace identification
  (openchain/etherscan lookups) before broadcasting.
- The world address changes whenever a deploy adds or removes a contract
  created before the World. After a fresh deploy or a restore, the stack writes
  the address into `WORLD` (`packages/contracts/.env.local`) and
  `VITE_WORLD_ADDRESS` (`packages/client/.env.local`); restart vite if you rely
  on the env value and not the URL parameter.
- "invalid chain id for signer" in the client → your gitignored
  `packages/client/.env.local` predates the 31337 standardization: set
  `VITE_CHAIN_ID=31337` then
  restart vite — dotenv is read at server start, not hot-reloaded.
- Set `LOCAL_PLAYER_WALLET_1`, `_2`, `_3` in `packages/contracts/.env.local` to
  give each wallet 10 ETH after every fresh local deploy; unset ones are skipped.
  This also skips the re-fund prompt. (`LOCAL_PLAYER_WALLET`, one address or a
  comma-separated list, still works.) Other wallets use `stack.sh fund <address>`.
- A wallet gets an account on a fresh deploy only when its operator is known:
  set `LOCAL_PLAYER_OPERATOR_n` next to `LOCAL_PLAYER_WALLET_n` and it is
  registered as `player<n>` (prefix from `SEED_NAME_PREFIX`) with 5 kamis and
  10000 MUSU before `base` is saved. The client only recognises an account whose
  operator is the key it holds, so an owner without one is funded and left to
  register in the client; `stack.sh seed` then gives it the kit.
  `seed <owner> --register <name> --operator <addr>` does the same by hand.
  Kamis come out of the gacha pool.
- Local env files are `.env.local` in both packages (renamed from `.env.puter`;
  the deploy tooling runs with `NODE_ENV=local`). Vite forbids `local` as a
  *mode* name, so `pnpm -F client dev:local` runs `--mode development`. Vite
  also auto-loads `.env.local` in every mode as a low-priority override — any
  key present there must be pinned explicitly in `.env.production`/`.env.testing`
  (done for `VITE_RPC_TRANSPORT_URL`) or prod-mode dev sessions inherit
  localhost values.
- Known data gotcha: fresh deploys crash during init-script generation if
  `deployment/world/data/**/*.csv` contains fractional uint values (e.g. a
  listing priced at `0.05`); the generator feeds `Number(row[...])` straight
  into ABI-encoding. Fix the data or round/scale in
  `deployment/world/state/*.ts`.
