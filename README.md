# ReactiveVault Sentinel

Autonomous cross-chain stop-loss and take-profit guardrail for a native-ETH vault, built on Reactive Network. Event delivery needs no off-chain bot, cron job, or keeper: the Reactive Network delivers every subscribed origin price event to the sentinel, and the sentinel fires a callback to the destination vault only when an armed threshold is breached. The demo origin feed is publisher-controlled so breaches can be triggered on demand; a production deployment would subscribe to a live price source. When a guardrail executes, the vault moves ETH out of its exposed balance into the configured `safeReserve` address. Because the asset remains native ETH at both addresses, this is a vault-custody accounting action only: it does not hedge ETH price declines, realize market-value profit, use a DEX, or claim a completed live testnet deployment.

**Live simulator:** https://aariv.xyz/reactive-vault-sentinel/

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
       |    - timestamp cooldown with stop-loss priority over take-profit
       |  emits Callback(destChainId, vault, gasLimit, payload)
       v
Destination chain callback proxy
       |  delivers the call, overwriting the first address argument
       |  with the RVM ID of the sentinel deployer
       v
  GuardedVaultCallback (locked callback payer)
       |  authorizedSenderOnly: msg.sender must be the chain's proxy
       |  rvmIdOnly: injected id must equal the bound deployer id
       |  re-verifies the breach against its own armed thresholds
       |  replay-dedupe, nonReentrant, owner pause/cancel/withdraw
       |  callback fee payments debit exposed equity under the same lock
       |  moves amountMoved ETH from exposed vault balance to safeReserve
       v
  StopLossExecuted / TakeProfitExecuted + deterministic ExecRecord log
```

Defense in depth: the sentinel filters and fires; the vault independently re-verifies authenticity (proxy + RVM ID), arming state, replay and the actual price breach before executing. The sentinel proposes, the vault disposes.

Implementation note: this build uses the legacy RN/ReactVM subscription model exposed by `reactive-lib` v0.2.0. Current Reactive documentation also covers the newer `reactive-lib-omni` path; the smoke run in `DEMO.md` is the delivery check for this legacy build.

## Economic execution and accounting

`safeReserve` defaults to the vault deployer so the existing deploy flow works without another constructor argument. The owner can point future protected transfers at a different nonzero address with `setSafeReserve`; the vault itself is rejected as its own reserve. Rotating the reserve does not move funds already protected at an earlier reserve.

Inside `GuardedVaultCallback`, `equityWei` is the exposed ETH still held by the vault contract and `protectedWei` is the cumulative amount this vault has moved into reserve. `exposureBps` is only the vault accounting ratio of `equityWei` to `equityWei + protectedWei`. It is not current reserve holdings, portfolio market value, or a measure of ETH price risk. A stop-loss moves all exposed ETH to `safeReserve`; a take-profit moves half of the exposed ETH, rounding in favor of protection. `protectedWei` is vault-attributable accounting, not a claim about unrelated funds already present at an external reserve address. Since both sides of the transfer are native ETH, the transfer does not hedge ETH price declines or realize market-value profit.

Callback fees are prepaid to the destination chain callback proxy reserve with `depositTo(vault)` before the first tick. The runbook checks `reserves(vault)` before execution and `debt(vault)` afterward. This prepaid reserve is required because the vault's custom ledgered `pay()` path exceeds the live proxy's 50,000 gas callback-payment budget. The vault still implements `pay()` and `coverDebt()` as a compatibility surface. Both routes share the vault reentrancy lock, debit the amount from `equityWei` before transfer, accumulate `callbackFeesWei`, and keep `equityWei <= address(this).balance` as the strict backing invariant. ETH forced into the contract outside `deposit()` and `receive()` is not silently exposed: it stays outside `equityWei` and outside guardrail transfers until the owner explicitly calls `syncEquity()`.

This implementation does not swap through a DEX and does not claim a live testnet deployment. The live deployment evidence still waits for funded testnet keys, as `DEMO.md` states.

## Contracts

| Contract | Chain role | File |
| --- | --- | --- |
| `OriginPriceFeed` | origin (Base Sepolia / Unichain Sepolia) | `src/OriginPriceFeed.sol` |
| `ReactiveVaultSentinel` | Reactive Network (Lasna 5318007) | `src/ReactiveVaultSentinel.sol` |
| `GuardedVaultCallback` | destination | `src/GuardedVaultCallback.sol` |

Live-verified network constants (checked 2026-11-23 against `dev.reactive.network/origins-and-destinations` and live RPC `eth_chainId`):

| Network | Chain ID | Callback proxy | RPC |
| --- | --- | --- | --- |
| Reactive Lasna (testnet) | 5318007 | `0x8888888888888888888888888888888888888888` | `https://lasna-rpc.rnk.dev` |
| Base Sepolia | 84532 | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` | `https://sepolia.base.org` |
| Unichain Sepolia | 1301 | `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` | `https://sepolia.unichain.org` |

Dependency: [`reactive-lib`](https://github.com/Reactive-Network/reactive-lib) v0.2.0, using the legacy subscription path, plus `forge-std` for tests. The official `reactive-smart-contract-demos` pin `reactive-lib` v0.1.1, and current Reactive documentation also covers `reactive-lib-omni`. Both dependencies are git submodules under `lib/`.

## How this differs from the official Uniswap V2 stop-loss demo

The official Reactive demo reacts to a price event and swaps through Uniswap V2. This entry moves native ETH from exposed vault equity to a safe reserve instead of swapping. It adds vault-side re-verification of the proxy, RVM ID, armed state, replay and price breach; per-asset replay and cooldown state; network-level subscription pause and resume; explicit safe-reserve and callback-fee accounting; and an offline simulator that mirrors the state machine. The official demo is a DEX order example, while this entry is a vault guardrail with a second enforcement layer on the destination chain.

## Interactive simulator

Open `index.html` in a browser. It is a fully offline, deterministic simulator of the exact pipeline above, labeled Simulator mode on screen; it makes zero network calls (fonts are self-hosted IBM Plex under the SIL OFL in `web/fonts/`). Drag the price slider, emit ticks, breach guardrails, run a seeded random walk, pause or disarm the vault, pause the sentinel subscription, and fire a forged callback to watch the callback proxy gate reject it.

- **Vault telemetry:** a headline band reads the vault guard state (guarded, disarmed, paused, sentinel halted, exited), the last oracle price with the guardrail zone it falls in, live exposure, exposed equity, protected reserve accounting and the stop-loss / take-profit execution split.
- **Price zone readout:** the price control flags SL or TP before you emit, using `classifyPrice`, the same inclusive comparisons `react()` applies (a Node test sweeps the slider range to prove they agree).
- **Topology:** an SVG flow (origin oracle, Reactive Network `react()`, callback proxy, guardian vault) lights the hops each action actually reached: emerald for accepted, amber for cooldown or a dropped delivery, crimson for rejections and the emergency pause.
- **Invariant strip:** proxy gate, RVM id binding, per asset replay guard, cooldown, vault re-verification, emergency pause and subscription, all read from simulator state.
- **Per asset lastSeq inspector:** a second engine instance in watch-all mode (`watchedAsset` unset) with three assets; tick, replay a stale seq, breach, or redeliver the last callback to see the sentinel and vault reject replays per asset while the other assets keep flowing.
- **Audit timeline, executions table and exposure chart:** every stage decision in order, each vault `ExecRecord`, and exposure over time.

The simulator's state machine (`web/simulator.js`) models successful transfers for the demo and is exercised by the Node test suite. It does not model balance shortfalls, reserve rejection, or proxy fee debits; those failure and fee paths are covered by the Forge suite instead.

## Setup

```bash
forge install        # pulls forge-std + reactive-lib submodules
forge build
cp .env.example .env # fill in a TESTNET-ONLY key (see warnings below)
```

## Tests and audits

```bash
forge test -vv       # 168 Solidity tests: unit, fuzz, rn/vm mode, e2e loop
npm test             # 111 Node tests: preflight + simulator state machine + static integrity
node scripts/cdp-audit.mjs   # headless Chrome audit: 4 viewports + screenshots
```

## Testnet deploy

Preflight probes all three RPCs, checks Foundry, and validates `.env` without ever printing secret values:

```bash
node scripts/reactive-preflight.mjs
```

Then the exact commands it prints, in order: origin feed + guarded vault on the destination chain, vault funding verification, the vault fee-reserve prefund and reserve verification, a Lasna sentinel dry run without `--broadcast` to verify the creation value, the sentinel broadcast, sentinel balance and subscription verification, arming, the take-profit tick, debt checks on both chains, then the stop-loss tick and final debt checks. Stop-loss priority means the take-profit cooldown does not force a wait before the stop-loss evidence leg. Full checklist in `DEMO.md`.

### Funding and fee-reserve order

`.env.example` sets `FUND_WEI=1000000000000000` (0.001 ETH) as Base Sepolia vault equity so the reserve transfer is measurable. That value is not the Lasna sentinel execution budget. Override it inline only for `deployReactive()` on Lasna:

```bash
# dry run first, without --broadcast
FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url https://lasna-rpc.rnk.dev -vvv
# confirm the simulated sentinel creation value is 200000000000000000 wei (0.2 lREACT), then broadcast
FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url https://lasna-rpc.rnk.dev --broadcast -vvv
```

That sends 0.2 lREACT with sentinel creation. Do not broadcast until the dry-run trace shows that exact creation value. `deployReactive()` requires at least 0.2 lREACT in `FUND_WEI`, verifies the Lasna chain ID and legacy system-contract code, and fails after creation if the new sentinel does not report `subscriptionActive()`. After broadcast, verify that the sentinel balance is positive and `subscriptionActive()` is true. After each tick, check both debts: the sentinel's `debt(address)` on the legacy system contract `0x0000000000000000000000000000000000fffFfF` and the vault's `debt(address)` through the destination callback proxy. Both should remain zero.

Before the first tick, confirm that the selected destination callback proxy has contract code, then prefund the vault's callback proxy reserve on Base Sepolia with `depositTo(vault)` (for example 0.0005 ETH). Use the interactive signer prompt or an encrypted keystore for that `cast send`; do not expand a private key into process arguments. Check that `reserves(vault)` is positive before execution and `debt(vault)` afterward. The reserve is prepaid because the custom ledgered `pay()` path exceeds the live 50,000 gas callback-payment budget.

### Important deploy note

The same deployer key must deploy `GuardedVaultCallback` and the `ReactiveVaultSentinel`: the callback proxy injects that deployer address as the authorized RVM ID, and `rvmIdOnly` binds on it. Deploying the two contracts from different keys produces a vault that rejects every authentic callback. Every deployment-stage entry point now binds its expected chain before broadcast: `deployOrigin()` and `publishTick()` use `ORIGIN_CHAIN_ID`, `deployDestination()` and `armDestination()` use `DESTINATION_CHAIN_ID`, and `deployReactive()` requires Lasna `5318007`. The destination deploy also rejects a callback proxy with no contract code before any funding transaction, so a wrong-RPC or wrong-proxy configuration fails closed.

### Safety notes

- `.env` is git-ignored. Never commit a private key anywhere; this repo's `.env.example` uses placeholders only.
- Everything here is testnet-only. The deployer key should be a throwaway funded only with faucet ETH.
- Guardrail thresholds are baked into the sentinel at construction: that is the "set it and forget it" contract. The destination vault's armed thresholds stay owner-editable on-chain as the live enforcement layer.
- `react()` writes `lastSeq`, `lastFiredAt` and `lastStopLossAt` inside the ReactVM copy; `pause()`/`resume()` run on the Reactive Network copy via `service.unsubscribe`/`service.subscribe`, which halts event delivery at the network level. A take-profit timestamp never suppresses a stop-loss. Repeated stop-loss callbacks remain rate-limited, and any prior callback still rate-limits another take-profit.

## Repo layout

```
src/                     the three contracts
script/DeploySentinel.s.sol   per-purpose forge deploy functions
scripts/reactive-preflight.mjs   env + RPC + tooling preflight
scripts/cdp-audit.mjs      headless Chrome CDP audit
test/                    168-test Foundry suite
test-node/               111-test Node suite (node:test, zero deps)
web/simulator.js         shared simulator state machine (UMD)
web/fonts/               self-hosted IBM Plex (SIL OFL 1.1)
index.html               interactive cross-chain simulator
docs/screenshots/        CDP audit captures
DEMO.md                  testnet evidence template (fills after deploy)
```

## License

MIT. See `LICENSE`.

## Hardening additions

The sentinel now pushes the watched asset into the Reactive subscription topic filter when a fixed asset is configured, so unrelated asset events are filtered by the network before they consume delivery and ReactVM work. Zero still means explicit wildcard mode. Replay sequence state is independent per asset. Cooldowns are asymmetric by action: a take-profit never suppresses a later stop-loss, repeated stop-loss callbacks stay rate-limited, and take-profit remains rate-limited after any callback. Stop-loss must stay below take-profit when both are configured, matching the long-position vault model; inverted or equal thresholds revert in both the sentinel and the vault. The deploy flow supports independent `ORIGIN_CHAIN_ID` and `DESTINATION_CHAIN_ID` values, so the walkthrough can be genuinely cross-chain instead of silently forcing both sides onto one chain.
