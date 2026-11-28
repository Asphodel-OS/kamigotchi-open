# Local development runbook

How to run Kamigotchi on your machine and work against it. Every command is
`bash scripts/services/stack.sh <command>` from the repo root. Most also run as
`pnpm --filter services <command>`. [`README.md`](README.md) explains how the
stack is built; this page is what to type.

## One-time setup

1. **Tools.** Node 22+, pnpm, and Foundry 1.9.0 or later (`foundryup`), which
   also installs Solar, the compiler local deploys use.
2. **Install.** `pnpm install` at the repo root.
3. **`packages/contracts/.env.local`**

   ```sh
   RPC="http://127.0.0.1:8545"
   PRIV_KEY="<anvil account #0 private key>"   # the local deployer
   WORLD=""                                    # the stack fills this in
   # your own wallets, up to three; each gets 10 ETH on a fresh deploy
   LOCAL_PLAYER_WALLET_1="0x..."
   # optional: that wallet's operator in the client. set it and the wallet also
   # gets an account, 5 kamis and 10000 MUSU on a fresh deploy
   LOCAL_PLAYER_OPERATOR_1="0x..."
   ```

4. **`packages/client/.env.local`**

   ```sh
   VITE_CHAIN_ID=31337
   VITE_RPC_TRANSPORT_URL="http://127.0.0.1:8545"
   VITE_WORLD_ADDRESS=""                       # the stack fills this in
   ```

## Every day

| You want to | Run |
| --- | --- |
| Start everything | `stack.sh start` |
| See what is running | `stack.sh status` |
| Watch the chain | `stack.sh watch` (own terminal tab, `q` quits) |
| Redeploy contracts as you save | `stack.sh dev` (own terminal tab, Ctrl-C stops) |
| Stop everything | `stack.sh stop` |

`start` prints the client URL. Open that URL, not a bare `localhost:3000`: the
client takes the world address from it.

The first `start` deploys a world (about 1.5 minutes) and saves it as the `base`
snapshot. Later starts restore `base` in a few seconds.

## Working on contracts

- **`stack.sh dev`** redeploys on save. A system takes about 4 seconds. A
  library redeploys every system that imports it (about 9 seconds for a widely
  used one). A save that doesn't compile changes nothing and prints the error.
- **`stack.sh upgrade HarvestStartSystem`** does one redeploy by hand. Separate
  several systems with commas.
- **A changed function signature** also updates that system's ABI in
  `packages/client/abi`. For the TypeScript types run
  `pnpm -F contracts build:abi:types`.
- **A new system or component**, or a change to `deploy.json` or world data,
  needs a fresh world: `stack.sh start --redeploy`.
- **A system that keeps its own storage** (`TokenPortalSystem`) comes back
  empty after any redeploy.

## Going back in time

| You want to | Run |
| --- | --- |
| Mark this moment | `stack.sh checkpoint` |
| Return to the mark (repeatable) | `stack.sh rollback` |
| Save the chain under a name | `stack.sh snapshot save before-quests` |
| Return to a saved chain | `stack.sh snapshot restore before-quests` |
| Return to the fresh world | `stack.sh snapshot restore base` |
| List or delete snapshots | `stack.sh snapshot list`, `stack.sh snapshot rm <name>` |
| Delete every snapshot, `base` included | `stack.sh snapshot clear` |
| Throw the world away and redeploy | `stack.sh start --redeploy` |

A checkpoint is instant but lives in anvil's memory: it is gone when anvil
stops. A snapshot is a file (about 150MB, 30 seconds to save) and survives.

After any of these an open client restarts itself. The exception is a
snapshot from a different deploy, which can have a different world address:
`restore` prints the client URL for it; open that one.

Anvil keeps only the last 256 blocks of state, so it doesn't fill the disk. A
read at an older block (`cast call --block`, a trace) fails.

The Kamigaze services, if you run them, are not rewound: they keep whatever
they indexed from the blocks that no longer exist.

## Wallets, accounts and items

| You want to | Run |
| --- | --- |
| Give a wallet ETH | `stack.sh fund 0x... [eth]` |
| Give your accounts 5 kamis and 10000 MUSU | `stack.sh seed` |
| Different amounts, one account | `stack.sh seed 0x... --kamis 2 --musu 500` |
| Create an account without the client | `stack.sh seed 0x... --register name --operator 0x...` |
| Give any item | `stack.sh give 0x... <itemIndex> <amount>` |
| See who holds which role | `stack.sh roles` |
| Check the item pool end to end | `stack.sh smoke` |

`seed` with no address covers every `LOCAL_PLAYER_WALLET_n`. A wallet has to be
registered first: either through the client, or with `--register` and the
operator address the client will use for it. Without the right operator the
client does not recognise the account.

## When something is wrong

| Symptom | Cause and fix |
| --- | --- |
| `port 3000 is held by another process` | Another checkout's client. Stop it and rerun `start`. |
| Game loads but no login or account prompt appears | The client is not on `localhost:3000`. Privy only allows the origins on its app's list, and the browser console shows `Origin not allowed`. |
| Client loads but shows an empty or wrong world | Opened without the URL `start` printed. Run `stack.sh status` and use the world address it shows. |
| Wallet rejects transactions after a rollback or restore | The wallet kept its old nonce. Clear its activity data (MetaMask: Settings → Advanced). |
| `invalid chain id for signer` | `VITE_CHAIN_ID` is not 31337 in `packages/client/.env.local`. Fix it and restart the client. |
| `the previous broadcast ... has unfinished operations` | A forge script was interrupted (Ctrl-C mid-run). For the `pnpm -F contracts world:*:local` commands, rerun with `--forge='--start-fresh'`. |
| Deploy fails while generating the init script | A CSV under `deployment/world/data` has a fractional value in an integer column. |
| Timers in the client look wrong | The chain clock is off. `stack.sh watch` shows the drift; `rollback` and `restore` correct it. |
| Behaviour differs from testnet | Local deploys compile with Solar. `STACK_COMPILER=solc stack.sh start --redeploy` uses the compiler test and prod use. |
| Nothing makes sense any more | `stack.sh stop`, then `stack.sh start --redeploy`. |

Logs are in `.local-stack/logs/`: `anvil.log`, `deploy.log`, `upgrade.log`,
`seed.log`, `client.log`. `stack.sh logs <name>` tails one, and `stack.sh logs`
tails them all.

## Kamigaze (optional)

The indexer, snapshot and streamer services need Docker and the `kamigaze` repo
checked out beside this one.

| You want to | Run |
| --- | --- |
| Start or stop all three and Postgres | `stack.sh kamigaze up`, `stack.sh kamigaze down` |
| See which are running | `stack.sh kamigaze status` |
| Control or tail one | `stack.sh kamigaze <indexer\|snapshot\|streamer> <up\|down\|logs>` |

## Settings

| Variable | Default | Effect |
| --- | --- | --- |
| `STACK_COMPILER` | `solar` | `solc` compiles local deploys with solc 0.8.28 (about 2.5 minutes for a fresh world, 20 seconds per upgrade) |
| `CLIENT_PORT` | `3000` | Port for the local client. Login only works on a port Privy's app allows, which is 3000 |
| `SEED_KAMIS`, `SEED_MUSU` | `5`, `10000` | Defaults for `seed` |
| `SEED_NAME_PREFIX` | `player` | Account names on a fresh deploy: `player1`… |

## Measuring gas

`pnpm -F contracts gas:breakdown [--solar] [--detail] [System…]` shows where the
gas goes inside a system call. See [`../gas/README.md`](../gas/README.md).
