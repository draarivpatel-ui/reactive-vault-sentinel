# DEMO - ReactiveVault Sentinel testnet evidence

Status: ready for 1-command testnet deploy with a parent-funded testnet wallet.
No live testnet deployment exists yet; the run still waits for funded testnet
keys. This file is the evidence template; every `<fill>` below gets replaced
with a real hash or address from the live testnet run, then linked from the BUIDL.

Target chains: Base Sepolia (84532) as origin and destination, Reactive Lasna
(5318007) as the reactive layer. Unichain Sepolia (1301) works identically by
changing `DESTINATION_CHAIN_ID`; the matching callback proxy is derived automatically
unless an explicit override is needed. The literal RPC and proxy commands below are
Base Sepolia-specific; when another destination is selected, use the rewritten
commands printed by preflight instead of editing only `DESTINATION_CHAIN_ID`.

A protected transfer is vault-custody accounting in native ETH. Because the asset
remains ETH at both addresses, the transfer does not hedge ETH price declines or
realize market-value profit. Evidence for either guardrail leg requires a positive
`ProtectedTransfer` amount in the destination callback receipt, not only a nonzero
`recordCount()`.

## Deployed addresses

| Contract | Chain | Address | Explorer |
| --- | --- | --- | --- |
| OriginPriceFeed | Base Sepolia | `<fill>` | `https://sepolia.basescan.org/address/<fill>` |
| GuardedVaultCallback | Base Sepolia | `<fill>` | `https://sepolia.basescan.org/address/<fill>` |
| ReactiveVaultSentinel | Lasna | `<fill>` | `https://lasna.reactscan.net/address/<fill>` |

## Full-loop transaction hashes (origin event -> callback)

Run the take-profit leg before the stop-loss leg so both executions still have
exposed ETH to move.

| Step | Chain | Tx hash | What it proves |
| --- | --- | --- | --- |
| 1. take-profit publishPrice tick | Base Sepolia | `<fill>` | first origin event emitted |
| 2. take-profit sentinel react() | Lasna | `<fill>` | first reactive tx processed, Callback emitted |
| 3. take-profit proxy callback | Base Sepolia | `<fill>` | TakeProfitExecuted and half the exposed ETH moved to safeReserve |
| 4. stop-loss publishPrice tick | Base Sepolia | `<fill>` | second origin event emitted |
| 5. stop-loss sentinel react() | Lasna | `<fill>` | second reactive tx processed, Callback emitted |
| 6. stop-loss proxy callback | Base Sepolia | `<fill>` | StopLossExecuted and the remaining exposed ETH moved to safeReserve |

## 10-minute runbook

1. Parent wallet funds the deployer with Base Sepolia ETH and Lasna testnet
   REACT, testnet only, throwaway key. Keep at least about 0.002 Base Sepolia
   ETH for vault equity, the fee reserve and gas. About 1 lREACT covers the
   derived Lasna deployment estimate plus the sentinel budget below.
2. `cp .env.example .env`, fill a 0x-prefixed `PRIVATE_KEY` + `WATCHED_ASSET` + thresholds.
   Keep positive vault funding: `FUND_WEI=1000000000000000` wei (`0.001 ETH`) or
   another positive testnet amount. `FUND_WEI=0` cannot produce positive reserve transfer evidence.
   This `.env` value is Base Sepolia vault equity only; it is
   not the Lasna sentinel execution budget, which is overridden inline in step 6.
   The default threshold and cooldown assumptions for the fixed example ticks
   below are `STOP_LOSS_E8=250000000000`, `TAKE_PROFIT_E8=300000000000`, and
   `COOLDOWN_SEC=60`: 3200 is above take-profit and 2300 is below stop-loss.
   These values are required when copying the fixed ticks verbatim. Set them in
   `.env` first; with any other configuration, use the tick prices printed by
   preflight. Preflight prints the inclusive valid tick `1` when
   `STOP_LOSS_E8=1`. A zero `STOP_LOSS_E8` or `TAKE_PROFIT_E8` disables that
   leg, and preflight marks the disabled leg skipped instead of printing a
   tick command for it.
3. Load the file with `set -a; source .env; set +a`, then run
   `node scripts/reactive-preflight.mjs` and continue only on `PREFLIGHT PASS`.
4. Run `deployOrigin()` then `deployDestination()` on Base Sepolia. Run each
   `forge script` once without `--broadcast` as a simulation, then again with
   `--broadcast`. Paste the printed addresses into `.env` as `ORIGIN_FEED` and
   `VAULT_CALLBACK`, then reload the file. The destination deploy first checks
   that the RPC chain ID matches `DESTINATION_CHAIN_ID` and reverts before
   broadcast on a mismatch. Confirm positive vault funding before continuing;
   both outputs below must be positive:

   ```bash
   cast call "$VAULT_CALLBACK" "equityWei()(uint256)" --rpc-url https://sepolia.base.org
   cast balance "$VAULT_CALLBACK" --rpc-url https://sepolia.base.org
   ```
5. Prefund the vault's callback proxy reserve on Base Sepolia before the first
   tick. This reserve pays callback fees because the custom ledgered `pay()`
   path exceeds the live proxy's 50,000 gas callback-payment budget. These
   literal proxy and RPC commands are Base Sepolia-specific. First confirm the
   proxy has contract code; empty `0x` means the chain or proxy is wrong. Use
   the interactive signer prompt or an encrypted keystore, never a private key
   expanded into process arguments:

   ```bash
   cast code 0x476F44b11F5C942c58f4c8E3d0300E5710743585 --rpc-url https://sepolia.base.org
   cast send 0x476F44b11F5C942c58f4c8E3d0300E5710743585 "depositTo(address)" "$VAULT_CALLBACK" --value 500000000000000 --rpc-url https://sepolia.base.org --interactive
   cast call 0x476F44b11F5C942c58f4c8E3d0300E5710743585 "reserves(address)(uint256)" "$VAULT_CALLBACK" --rpc-url https://sepolia.base.org
   ```

   The example value is 0.0005 ETH. `reserves(vault)` must be positive before
   execution; check `debt(vault)` after each callback.
6. Deploy the sentinel on Lasna with its own REACT budget. The inline override
   is intentional: it does not change the `.env` vault-equity value used on
   Base Sepolia.

   ```bash
   # dry run first, without --broadcast
   FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url https://lasna-rpc.rnk.dev -vvv
   # confirm the simulated sentinel creation value is 200000000000000000 wei (0.2 lREACT), then broadcast
   FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url https://lasna-rpc.rnk.dev --broadcast -vvv
   # copy the deployed sentinel address from the Lasna broadcast output, then run: export SENTINEL_ADDR=0x...
   cast balance "$SENTINEL_ADDR" --rpc-url https://lasna-rpc.rnk.dev
   cast call "$SENTINEL_ADDR" "subscriptionActive()(bool)" --rpc-url https://lasna-rpc.rnk.dev
   cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url https://lasna-rpc.rnk.dev
   ```

   `FUND_WEI=200000000000000000` is 0.2 lREACT. Do not broadcast until the
   dry-run trace shows that exact sentinel creation value. After broadcast the
   sentinel balance must be positive and `subscriptionActive()` must be true.
   Debt is zero before any tick regardless of funding; the meaningful check is
   after each tick.
7. Run `armDestination()` on Base Sepolia.
8. Fire the take-profit leg first:

   ```bash
   TICK_PRICE_E8=320000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "publishTick()" --rpc-url https://sepolia.base.org --broadcast -vvv
   ```

   Paste the origin transaction hash into the search at
   `https://lasna.reactscan.net`, open the reactive transaction, then read its
   callback status and call tree. Do not rely on a direct Lasna log query for
   `GuardrailFired`: that event is emitted only inside the ReactVM-side legacy
   execution path and can be absent from the Lasna transaction log view even
   when the loop worked. Open the Base Sepolia callback receipt and confirm
   `TakeProfitExecuted`, a positive `ProtectedTransfer` amount, and no
   `PaymentFailure`. Before sending the stop-loss tick, check both debts; both
   should be zero:

   ```bash
   cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url https://lasna-rpc.rnk.dev
   cast call 0x476F44b11F5C942c58f4c8E3d0300E5710743585 "debt(address)(uint256)" "$VAULT_CALLBACK" --rpc-url https://sepolia.base.org
   ```
9. Fire the stop-loss leg. Stop-loss has priority over the take-profit cooldown,
   so no cross-action cooldown wait is required after the take-profit tick:

    ```bash
    TICK_PRICE_E8=230000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "publishTick()" --rpc-url https://sepolia.base.org --broadcast -vvv
    ```

    Search this second origin hash on `https://lasna.reactscan.net`, open the
    reactive transaction, then open the Base Sepolia callback receipt and confirm
    `StopLossExecuted`, a positive `ProtectedTransfer` amount, and no
    `PaymentFailure`.
10. Verify the end state: `recordCount()` is 2, proxy `debt(vault)` is 0, and
    sentinel `debt` on the Lasna legacy system contract is 0. `recordCount()` is
    supporting evidence only; each claimed leg still needs a positive
    `ProtectedTransfer` amount in its destination receipt.

    ```bash
    cast call "$VAULT_CALLBACK" "recordCount()(uint256)" --rpc-url https://sepolia.base.org
    cast call 0x476F44b11F5C942c58f4c8E3d0300E5710743585 "debt(address)(uint256)" "$VAULT_CALLBACK" --rpc-url https://sepolia.base.org
    cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url https://lasna-rpc.rnk.dev
    ```

    Fill the six hash slots above only from real explorer transactions after
    each callback shows a positive `ProtectedTransfer` amount.
11. Record the sub-3-minute demo video: repo tour -> simulator -> the six
    live transactions.
