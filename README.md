# ReactiveVault Sentinel

Autonomous cross-chain stop-loss and take-profit guardrail for a vault, built on Reactive Network. No bots, no cron, no keepers: the network itself delivers every origin price event to the sentinel, and the sentinel fires a callback to the destination vault only when an armed threshold is breached.

Built for the Reactive Omni Buildathon, "Set It and Forget It" track: arm it once, walk away, and the contracts guard the position.

## Deploy status

Ready for 1-command testnet deploy with a funded testnet wallet (see `scripts/reactive-preflight.mjs`). Nothing in this repo has been deployed to Lasna, Base Sepolia, Unichain Sepolia or any mainnet; `DEMO.md` is the template that fills with real tx hashes after the testnet run.

## Architecture

```
Origin chain (Base Sepolia 84532 or Unichain Sepolia 1301)
  OriginPriceFeed.publishPrice(asset, priceE8)
       |  emits PriceUpdated(asset, priceE8, timestamp, seq)
       v
Reactive Network - Lasna testnet (chain 5318007)
  ReactiveVaultSentinel (AbstractReactive)
       |  RN copy: constructor subscribes via ISystemContract.subscribe
       |  ReactVM copy: react(LogRecord)
       |    - topic/chain/contract/asset filters
       |    - per-asset seq replay defense
       |    - armed stop-loss / take-profit thresholds
       |    - timestamp cooldown (Base Sepolia has 200ms blocks)
       |  emits Callback(destChainId, vault, gasLimit, payload)
       v
Destination chain callback proxy
       |  delivers the call, overwriting the first address argument
       |  with the RVM ID of the sentinel deployer
       v
  GuardedVaultCallback (AbstractCallback)
       |  authorizedSenderOnly: msg.sender must be the chain's proxy
       |  rvmIdOnly: injected id must equal the bound deployer id
       |  re-verifies the breach against its own armed thresholds
       |  replay-dedupe, nonReentrant, owner pause/cancel/withdraw
       v
  StopLossExecuted / TakeProfitExecuted + deterministic ExecRecord log
```

Defense in depth: the sentinel filters and fires; the vault independently re-verifies authenticity (proxy + RVM ID), arming state, replay and the actual price breach before executing. The sentinel proposes, the vault disposes.

## Contracts

| Contract | Chain role | File |
| --- | --- | --- |
| `OriginPriceFeed` | origin (Base Sepolia / Unichain Sepolia) | `src/OriginPriceFeed.sol` |
| `ReactiveVaultSentinel` | Reactive Network (Lasna 5318007) | `src/ReactiveVaultSentinel.sol` |
| `GuardedVaultCallback` | destination | `src/GuardedVaultCallback.sol` |

Live-verified network constants (checked 2026-11-23 against `docs.reactive.network/origins-and-destinations` and live RPC `eth_chainId`):

| Network | Chain ID | Callback proxy | RPC |
| --- | --- | --- | --- |
| Reactive Lasna (testnet) | 5318007 | `0x8888888888888888888888888888888888888888` | `https://lasna-rpc.rnk.dev` |
| Base Sepolia | 84532 | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` | `https://sepolia.base.org` |
| Unichain Sepolia | 1301 | `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` | `https://sepolia.unichain.org` |

Dependency: [`reactive-lib`](https://github.com/Reactive-Network/reactive-lib) v0.2.0 (the same library the official `reactive-smart-contract-demos` use) plus `forge-std` for tests. Both are git submodules under `lib/`.

## Interactive simulator

Open `index.html` in a browser. It is a fully offline, deterministic simulator of the exact pipeline above, labeled Simulator mode on screen; it makes zero network calls (fonts are self-hosted IBM Plex under the SIL OFL in `web/fonts/`). Drag the price slider, emit ticks, breach guardrails, run a seeded random walk, pause or disarm the vault, pause the sentinel subscription, and fire a forged callback to watch the callback proxy gate reject it.

- **Vault telemetry:** a headline band reads the vault guard state (guarded, disarmed, paused, sentinel halted, exited), the last oracle price with the guardrail zone it falls in, live exposure and the stop-loss / take-profit execution split.
- **Price zone readout:** the price control flags SL or TP before you emit, using `classifyPrice`, the same inclusive comparisons `react()` applies (a Node test sweeps the slider range to prove they agree).
- **Topology:** an SVG flow (origin oracle, Reactive Network `react()`, callback proxy, guardian vault) lights the hops each action actually reached: emerald for accepted, amber for cooldown or a dropped delivery, crimson for rejections and the emergency pause.
- **Invariant strip:** proxy gate, RVM id binding, per asset replay guard, cooldown, vault re-verification, emergency pause and subscription, all read from simulator state.
- **Per asset lastSeq inspector:** a second engine instance in watch-all mode (`watchedAsset` unset) with three assets; tick, replay a stale seq, breach, or redeliver the last callback to see the sentinel and vault reject replays per asset while the other assets keep flowing.
- **Audit timeline, executions table and exposure chart:** every stage decision in order, each vault `ExecRecord`, and exposure over time.

The simulator's state machine (`web/simulator.js`) mirrors the contracts one-for-one and is exercised by the Node test suite.

## Setup

```bash
forge install        # pulls forge-std + reactive-lib submodules
forge build
cp .env.example .env # fill in a TESTNET-ONLY key (see warnings below)
```

## Tests and audits

```bash
forge test -vv       # 125 Solidity tests: unit, fuzz, rn/vm mode, e2e loop
npm test             # 75 Node tests: preflight + simulator state machine
node scripts/cdp-audit.mjs   # headless Chrome audit: 4 viewports + screenshots
```

## Testnet deploy (3 steps)

Preflight probes all three RPCs, checks Foundry, and validates `.env` without ever printing secret values:

```bash
node scripts/reactive-preflight.mjs
```

Then the exact commands it prints, in order: origin feed + guarded vault on the destination chain, sentinel on Lasna, arm the vault, then `publishTick()` at a breaching price to trigger the full loop. Full checklist in `DEMO.md`.

### Important deploy note

The same deployer key must deploy `GuardedVaultCallback` and the `ReactiveVaultSentinel`: the callback proxy injects that deployer address as the authorized RVM ID, and `rvmIdOnly` binds on it. Deploying the two contracts from different keys produces a vault that rejects every authentic callback.

### Safety notes

- `.env` is git-ignored. Never commit a private key anywhere; this repo's `.env.example` uses placeholders only.
- Everything here is testnet-only. The deployer key should be a throwaway funded only with faucet ETH.
- Guardrail thresholds are baked into the sentinel at construction: that is the "set it and forget it" contract. The destination vault's armed thresholds stay owner-editable on-chain as the live enforcement layer.
- `react()` writes `lastSeq`/`lastFiredAt` inside the ReactVM copy; `pause()`/`resume()` run on the Reactive Network copy via `service.unsubscribe`/`service.subscribe`, which halts event delivery at the network level.

## Repo layout

```
src/                     the three contracts
script/DeploySentinel.s.sol   per-purpose forge deploy functions
scripts/reactive-preflight.mjs   env + RPC + tooling preflight
scripts/cdp-audit.mjs      headless Chrome CDP audit
test/                    125-test Foundry suite
test-node/               75-test Node suite (node:test, zero deps)
web/simulator.js         shared simulator state machine (UMD)
web/fonts/               self-hosted IBM Plex (SIL OFL 1.1)
index.html               interactive cross-chain simulator
docs/screenshots/        CDP audit captures
DEMO.md                  testnet evidence template (fills after deploy)
```

## License

MIT. See `LICENSE`.

## Hardening additions

The sentinel now pushes the watched asset into the Reactive subscription topic filter when a fixed asset is configured, so unrelated asset events are filtered by the network before they consume delivery and ReactVM work. Zero still means explicit wildcard mode. Callback cooldown and replay sequence state are independent per asset. Stop-loss must stay below take-profit when both are configured, matching the long-position vault model; inverted or equal thresholds revert in both the sentinel and the vault. The deploy flow supports independent `ORIGIN_CHAIN_ID` and `DESTINATION_CHAIN_ID` values, so the walkthrough can be genuinely cross-chain instead of silently forcing both sides onto one chain.
