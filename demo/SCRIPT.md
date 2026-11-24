# Demo script - ReactiveVault Sentinel

Narrated walkthrough rendered by `scripts/record-demo.mjs` into
`reactive-vault-sentinel-demo.mp4` (160.8s, 1920x1080, H.264 + AAC).
Voiceover: macOS `say` (voice "Samantha", rate 182), one chunk per cue, gaps
reassembled deterministically. Captions: burned into the video and shipped as the
companion `reactive-vault-sentinel-demo.srt`.

## Honesty note

Everything on screen is the deterministic local simulator in `index.html` +
`web/simulator.js`, served on an ephemeral loopback port. The simulator mirrors
the real Reactive Network architecture 1:1 (origin PriceUpdated event ->
`react()` in the ReactVM -> `Callback` record -> callback proxy -> guarded
vault `executeGuardrail`). No live Lasna, Base Sepolia or mainnet transactions
are claimed in this video; `DEMO.md` fills with real hashes after the testnet
run. The multi-asset and verification panels are injected overlays driven by the
same unmodified `SentinelSim` engine and the real output of this run's test
commands (`demo/test-proof.txt`).

## Cues

| Scene | Start | Narration |
| --- | --- | --- |
| **1. intro** | 00:00:00.600 | ReactiveVault Sentinel is an autonomous cross-chain guardrail for a vault position. |
|  | 00:00:05.433 | A price feed on Base Sepolia, a sentinel on the Reactive Lasna testnet, and a guarded vault on the destination chain. |
|  | 00:00:12.554 | No bots, no cron, no keepers. The network itself delivers every price event. |
| **2. arch** | 00:00:18.585 | The OriginPriceFeed emits permissioned price ticks, each stamped with a per-asset sequence number. |
|  | 00:00:24.268 | On Lasna, the sentinel's react function fires a callback only on a real breach. |
|  | 00:00:29.400 | The vault authenticates the caller, the deployer identity, and the breach itself before moving a single wei. |
| **3. tick** | 00:00:36.217 | A routine tick flows through the whole loop. |
|  | 00:00:38.717 | The origin stamps a sequence number, delivery hands the log to react, and with nothing breached the sentinel stays quiet. |
| **4. tp** | 00:00:46.263 | Now the price runs through the armed take profit at thirty two hundred dollars. |
|  | 00:00:50.619 | react emits the callback, the proxy delivers it, the vault re-verifies every gate, and TakeProfitExecuted halves the exposure. |
|  | 00:00:58.517 | Each execution lands on the equity curve and in the deterministic record log. |
| **5. cool** | 00:01:03.310 | A second breach inside the cooldown window is suppressed at the sentinel. |
|  | 00:01:07.342 | Sixty seconds must pass between callbacks, built for a chain with two hundred millisecond blocks. |
|  | 00:01:13.436 | Advance the clock and the stop loss breach fires the same verified loop, taking the vault fully flat. |
| **6. pause** | 00:01:19.866 | The vault can refuse on its own authority. With the emergency pause engaged, even a valid callback is rejected at the door. |
|  | 00:01:27.049 | Proxy delivered and identity verified, and still the paused vault turns it away. |
|  | 00:01:32.047 | A guardian call unpauses, the next breach executes, and the recovery path is proven end to end. |
| **7. forge** | 00:01:38.523 | A forged callback injected straight at the vault never reaches the guardrail logic. |
|  | 00:01:43.101 | The sender is not the chain's callback proxy, so the very first gate rejects it outright. |
| **8. multi** | 00:01:48.862 | Oracle drift is caught per asset. The feed, the sentinel, and the vault each keep a sequence counter keyed by asset. |
|  | 00:01:55.815 | Each asset advances its own counter independently. |
|  | 00:01:59.082 | Replay an old sequence number for one asset and the sentinel rejects it while the others keep flowing. |
|  | 00:02:04.553 | A breach still executes for the other assets, and a replayed delivery is rejected a second time by the vault itself. |
| **9. proof** | 00:02:11.679 | One hundred sixteen Foundry tests and sixty six Node tests pass on this exact commit. |
|  | 00:02:17.122 | A headless audit drives real pointer clicks with zero console errors. |
| **10. close** | 00:02:21.764 | Proxy authentication, identity binding, per-asset replay defense, a timestamp cooldown, and independent re-verification. |
|  | 00:02:30.163 | The sentinel proposes, and the vault disposes. |
|  | 00:02:33.352 | Arm it once, walk away, and let the network stand guard. ReactiveVault Sentinel, Set It and Forget It. |

## Verification shown on screen

```
ReactiveVault Sentinel - verification proof
commit: 03a5b31 (captured during scripts/record-demo.mjs)

$ forge test
  4 suites: 116 tests passed, 0 failed, 0 skipped
$ node --test test-node/
  tests 66, pass 66, fail 0
$ node scripts/cdp-audit.mjs --out <scratch>
  CDP AUDIT PASS: 0 console errors, 0 exceptions, 0 overflow, 2 screenshots
$ hark_honesty_and_defect_harness.py --audit <repo>
  Audited 77 files in reactive-vault-sentinel: 0 violation(s).
```

## Reproduce

```bash
nice -n 15 node scripts/record-demo.mjs
```

Rendered output: h264 1920x1080 yuv420p, aac 24000 Hz, 161.83s, 6.9 MB, faststart=true
