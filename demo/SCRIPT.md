# Demo script - ReactiveVault Sentinel

Narrated walkthrough rendered by `scripts/record-demo.mjs` into
`reactive-vault-sentinel-demo.mp4` (163.0s, 1920x1080, H.264 + AAC).
Voiceover: macOS `say` (voice "Samantha", rate 190), one chunk per cue, gaps
reassembled deterministically. Captions: burned into the video and shipped as the
companion `reactive-vault-sentinel-demo.srt`.

## Honesty note

Everything on screen is the deterministic local simulator in `index.html` +
`web/simulator.js`, served on an ephemeral loopback port. The simulator mirrors
the real Reactive Network architecture 1:1 (origin PriceUpdated event ->
`react()` in the ReactVM -> `Callback` record -> callback proxy -> guarded
vault `executeGuardrail`). No live Lasna, Base Sepolia or mainnet transactions
are claimed in this video; `DEMO.md` fills with real hashes after the testnet
run. Every panel on screen is native to the revamped workstation UI (topology
sweep, per-asset lastSeq inspector, invariant strip, audit timeline, executions
table, exposure chart). The only injected overlay is the verification panel,
which quotes the real output of this run's test commands
(`demo/test-proof.txt`).

## Cues

| Scene | Start | Narration |
| --- | --- | --- |
| **1. intro** | 00:00:00.600 | ReactiveVault Sentinel is an autonomous cross-chain guardrail for a vault position. |
|  | 00:00:05.271 | A price feed on Base Sepolia, a sentinel on the Reactive Lasna network, and a guarded vault on the destination chain. |
|  | 00:00:12.114 | The desk runs offline in simulator mode, and a seven check strip tracks every contract invariant live. |
| **2. topo** | 00:00:18.340 | The topology traces the real pipeline, from the origin oracle to react, the callback proxy, and the guardian vault. |
|  | 00:00:25.571 | Every action lights only the hops it reached, emerald for a pass, amber for a warning, crimson for a rejection. |
| **3. tick** | 00:00:32.570 | A routine tick flows through the whole loop. |
|  | 00:00:34.990 | The origin stamps a sequence number, the sweep crosses to react, and with nothing breached the sentinel stays quiet. |
| **4. tp** | 00:00:42.014 | Now the price runs through the armed take profit at thirty two hundred dollars. |
|  | 00:00:46.220 | react emits the callback, the proxy delivers it, the vault re-verifies every gate, and the record lands in the executions table. |
|  | 00:00:53.677 | The exposure chart steps the vault down on every execution and pins each one with a marker. |
| **5. cool** | 00:00:59.029 | A second breach inside the cooldown window is suppressed at the sentinel. |
|  | 00:01:02.923 | The sweep stalls amber at the reactive node. Sixty seconds must pass between callbacks on a two hundred millisecond block chain. |
|  | 00:01:10.224 | Advance the clock and the stop loss fires the same verified loop, taking the vault fully flat. |
| **6. pause** | 00:01:16.097 | The vault can refuse on its own authority. With the emergency pause engaged, a valid callback is still rejected. |
|  | 00:01:22.620 | Proxy delivered, identity verified, and the paused vault still turns it away, burning crimson. |
|  | 00:01:28.525 | A guardian call unpauses, the next breach executes, and the recovery path is proven end to end. |
| **7. forge** | 00:01:34.781 | A forged callback injected straight at the vault never reaches the guardrail logic. |
|  | 00:01:39.197 | The sender is not the chain's callback proxy, so the first gate rejects it and the forged sender stub flares crimson. |
| **8. multi** | 00:01:46.027 | Oracle drift is caught per asset in the built-in inspector, a second engine in watch-all mode tracking every sequence. |
|  | 00:01:52.321 | Interleave ticks across all three assets and each counter advances on its own. |
|  | 00:01:56.749 | Replay a stale sequence on one asset and the sentinel rejects it while the others keep flowing. |
|  | 00:02:01.768 | A stop loss breach on another asset still runs the full verified loop, lighting every hop emerald. |
|  | 00:02:07.357 | Redeliver that same callback and the vault itself rejects the duplicate, replay defense at both layers. |
| **9. proof** | 00:02:13.543 | One hundred sixteen Foundry tests and sixty six Node tests pass on this exact commit. |
|  | 00:02:18.789 | A headless audit drives real pointer clicks with zero console errors and a zero violation honesty pass. |
| **10. close** | 00:02:25.196 | Proxy authentication, identity binding, replay defense, a timestamp cooldown, and independent re-verification. |
|  | 00:02:32.784 | The sentinel proposes, and the vault disposes. |
|  | 00:02:35.859 | Arm it once, walk away, and let the network stand guard. ReactiveVault Sentinel, Set It and Forget It. |

## Verification shown on screen

```
ReactiveVault Sentinel - verification proof
commit: 8340865 (captured during scripts/record-demo.mjs)

$ forge test
  4 suites: 116 tests passed, 0 failed, 0 skipped
$ node --test test-node/
  tests 66, pass 66, fail 0
$ node scripts/cdp-audit.mjs --out <scratch>
  CDP AUDIT PASS: 0 console errors, 0 exceptions, 0 overflow, 2 screenshots
$ hark_honesty_and_defect_harness.py --audit <repo>
  Audited 78 files in reactive-vault-sentinel: 0 violation(s).
```

## Reproduce

```bash
nice -n 15 node scripts/record-demo.mjs
```

Rendered output: h264 1920x1080 yuv420p, aac 24000 Hz, 164.90s, 9.4 MB, faststart=true
