# DEMO - ReactiveVault Sentinel testnet evidence

Status: ready for 1-command testnet deploy with a parent-funded testnet wallet.
No live testnet deployment exists yet; the run still waits for funded testnet
keys. This file is the evidence template; every `<fill>` below gets replaced
with a real hash or address from the live testnet run, then linked from the BUIDL.

Target chains: Base Sepolia (84532) as origin and destination, Reactive Lasna
(5318007) as the reactive layer. Unichain Sepolia (1301) works identically by
changing `DESTINATION_CHAIN_ID`; the matching callback proxy is derived automatically
unless an explicit override is needed.

## Deployed addresses

| Contract | Chain | Address | Explorer |
| --- | --- | --- | --- |
| OriginPriceFeed | Base Sepolia | `<fill>` | `https://sepolia.basescan.org/address/<fill>` |
| GuardedVaultCallback | Base Sepolia | `<fill>` | `https://sepolia.basescan.org/address/<fill>` |
| ReactiveVaultSentinel | Lasna | `<fill>` | `https://lasna.reactscan.net/address/<fill>` |

## Full-loop transaction hashes (origin event -> callback)

| Step | Chain | Tx hash | What it proves |
| --- | --- | --- | --- |
| 1. publishPrice tick | Base Sepolia | `<fill>` | origin event emitted |
| 2. sentinel react() | Lasna | `<fill>` | reactive tx processed, Callback emitted |
| 3. proxy callback | Base Sepolia | `<fill>` | StopLossExecuted and a positive ETH amount moved to safeReserve |
| 4. (optional) take-profit loop | Base Sepolia | `<fill>` | second guardrail path |

## 10-minute runbook

1. Parent wallet funds the deployer with Base Sepolia ETH (faucet) and Lasna
   testnet REACT (Reactive faucet) - testnet only, throwaway key.
2. `cp .env.example .env`, fill a 0x-prefixed `PRIVATE_KEY` + `WATCHED_ASSET` + thresholds.
   Keep positive vault funding: `FUND_WEI=1000000000000000` wei (`0.001 ETH`) or
   another positive testnet amount. `FUND_WEI=0` cannot produce positive reserve
   transfer evidence.
3. `node scripts/reactive-preflight.mjs` - all checks green.
4. `deployOrigin()` then `deployDestination()` on Base Sepolia; paste addresses.
   The destination deploy first checks that the RPC chain ID matches
   `DESTINATION_CHAIN_ID` and reverts before broadcast on a mismatch.
5. `deployReactive()` on Lasna; `armDestination()` on Base Sepolia.
6. `publishTick()` with `TICK_PRICE_E8` below `STOP_LOSS_E8`.
7. Watch the loop on `lasna.reactscan.net` (reactive tx) and
   `sepolia.basescan.org` (callback execution). Fill in the hashes above only
   after the callback execution shows a positive reserve transfer.
8. Record the sub-3-minute demo video: repo tour -> simulator -> the three
   live transactions.
