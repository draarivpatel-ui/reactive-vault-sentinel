import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import pkg from "../web/simulator.js";

const { createSimulator, ACTION_STOP_LOSS, ACTION_TAKE_PROFIT, CALLBACK_GAS_LIMIT } = pkg;

const CFG = {
  originChainId: 84532,
  destinationChainId: 84532,
  watchedAsset: "0xASSETdemo",
  deployerRvmId: "0xDEPLOYERrvm",
  callbackProxy: "0xPROXY",
  stopLossE8: 1800e8,
  takeProfitE8: 3200e8,
  cooldownSec: 60,
  seed: 7,
};

function lastTraces(sim, n = 4) { return sim.trace.slice(-n); }
function hasStage(traces, stage, ok) {
  return traces.some((t) => t.stage === stage && (ok === undefined || t.ok === ok));
}

test("simulator initializes with armed guardrails and seeded equity", () => {
  const sim = createSimulator(CFG);
  assert.equal(sim.dest.guard.armed, true);
  assert.equal(sim.dest.guard.stopLossE8, CFG.stopLossE8);
  assert.equal(sim.dest.guard.takeProfitE8, CFG.takeProfitE8);
  assert.equal(sim.dest.equityWei, 1000000);
  assert.equal(sim.dest.exposureBps, 10000);
  assert.equal(sim.rn.subscriptionActive, true);
});

test("tick inside thresholds produces no callback and no vault record", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(2500e8);
  assert.equal(sim.dest.executionLog.length, 0);
  assert.equal(hasStage(lastTraces(sim), "callback"), false);
  const react = sim.trace.find((t) => t.stage === "reactive");
  assert.match(react.detail, /no guardrail breached/);
});

test("stop-loss breach walks all five pipeline stages", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  const stages = sim.trace.map((t) => t.stage);
  for (const s of ["origin", "delivery", "reactive", "callback", "vault"]) {
    assert.ok(stages.includes(s), `missing stage ${s}`);
  }
  assert.equal(sim.dest.executionLog.length, 1);
  assert.equal(sim.dest.executionLog[0].action, ACTION_STOP_LOSS);
});

test("stop-loss zeroes exposure and records the move", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  assert.equal(sim.dest.exposureBps, 0);
  const rec = sim.dest.executionLog[0];
  assert.equal(rec.before, 10000);
  assert.equal(rec.after, 0);
  assert.equal(rec.moved, 1000000);
});

test("stop-loss moves all exposed equity into the protected reserve", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  assert.equal(sim.dest.equityWei, 0);
  assert.equal(sim.dest.protectedWei, 1000000);
  assert.ok(sim.trace.some((t) => /safeReserve/.test(t.detail)), "execution trace must name the safe reserve transfer");
});

test("take-profit breach halves exposure", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(3300e8);
  assert.equal(sim.dest.executionLog[0].action, ACTION_TAKE_PROFIT);
  assert.equal(sim.dest.exposureBps, 5000);
  assert.equal(sim.dest.executionLog[0].moved, 500000);
});

test("take-profit moves half of exposed equity into the protected reserve", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(3300e8);
  assert.equal(sim.dest.equityWei, 500000);
  assert.equal(sim.dest.protectedWei, 500000);
});

test("stop-loss fires at exact boundary", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1800e8);
  assert.equal(sim.dest.executionLog.length, 1);
});

test("one unit above stop-loss does not fire", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1800e8 + 1);
  assert.equal(sim.dest.executionLog.length, 0);
});

test("take-profit fires at exact boundary", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(3200e8);
  assert.equal(sim.dest.executionLog.length, 1);
});

test("one unit below take-profit does not fire", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(3200e8 - 1);
  assert.equal(sim.dest.executionLog.length, 0);
});

test("replay: same seq delivered twice fires once", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  // Re-deliver the identical log record through react() directly.
  sim.react({
    chain_id: CFG.originChainId,
    _contract: sim.config.originFeed,
    topic_0: pkg.PRICE_UPDATED_TOPIC_0,
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1600e8, timestamp: sim.now, seq: 1 },
  });
  assert.equal(sim.dest.executionLog.length, 1);
  assert.ok(sim.trace.some((t) => t.stage === "reactive" && !t.ok && /replay rejected/.test(t.detail)));
});

test("older seq after newer is rejected as replay", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(2500e8, {}); // seq 1, no breach
  sim.react({
    chain_id: CFG.originChainId,
    _contract: sim.config.originFeed,
    topic_0: pkg.PRICE_UPDATED_TOPIC_0,
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1600e8, timestamp: sim.now, seq: 5 },
  });
  assert.equal(sim.dest.executionLog.length, 1); // seq 5 breach fires
  sim.react({
    chain_id: CFG.originChainId,
    _contract: sim.config.originFeed,
    topic_0: pkg.PRICE_UPDATED_TOPIC_0,
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1500e8, timestamp: sim.now, seq: 4 },
  });
  assert.equal(sim.dest.executionLog.length, 1); // seq 4 rejected
});

test("cooldown suppresses a second breach inside the window", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8, { dt: 1 });
  sim.emitTick(1600e8, { dt: 10 });
  assert.equal(sim.dest.executionLog.length, 1);
  assert.ok(sim.trace.some((t) => /cooldown active/.test(t.detail)));
});

test("first fire is never cooldown-blocked", () => {
  const sim = createSimulator({ ...CFG, cooldownSec: 999999 });
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.length, 1);
});

test("breach after cooldown window fires again", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  sim.tickTime(61);
  sim.emitTick(1600e8);
  assert.equal(sim.dest.executionLog.length, 2);
});

test("take-profit cooldown does not suppress a subsequent stop-loss", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(4000e8, { dt: 1 });
  sim.emitTick(1700e8, { dt: 2 });
  assert.equal(sim.dest.executionLog.length, 2);
  assert.equal(sim.dest.executionLog[0].action, ACTION_TAKE_PROFIT);
  assert.equal(sim.dest.executionLog[1].action, ACTION_STOP_LOSS);
  assert.equal(sim.rvm.lastStopLossAt[CFG.watchedAsset] > 0, true);
});

test("repeated stop-loss remains rate-limited after the priority override", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(4000e8, { dt: 1 });
  sim.emitTick(1700e8, { dt: 2 });
  sim.emitTick(1600e8, { dt: 3 });
  assert.equal(sim.dest.executionLog.length, 2);
  assert.ok(sim.trace.some((t) => /cooldown active/.test(t.detail)));
});

test("a prior stop-loss still suppresses take-profit inside the cooldown", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8, { dt: 1 });
  sim.emitTick(4000e8, { dt: 2 });
  assert.equal(sim.dest.executionLog.length, 1);
  assert.equal(sim.dest.executionLog[0].action, ACTION_STOP_LOSS);
});

test("wildcard sentinel tracks seq per asset so interleaved assets both fire", () => {
  const sim = createSimulator({ ...CFG, watchedAsset: null, cooldownSec: 0 });
  sim.emitTick(1700e8, { asset: "0xAAA" });
  sim.emitTick(1700e8, { asset: "0xBBB" });
  assert.equal(sim.dest.executionLog.length, 2);
  assert.equal(sim.rvm.lastSeq["0xAAA"], 1);
  assert.equal(sim.rvm.lastSeq["0xBBB"], 1);
});

test("non-breaching ticks still consume seq for ordering", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(2500e8);
  sim.emitTick(2400e8);
  assert.equal(sim.rvm.lastSeq[CFG.watchedAsset], 2);
});

test("wrong chain id is ignored", () => {
  const sim = createSimulator(CFG);
  sim.react({
    chain_id: 1301,
    _contract: sim.config.originFeed,
    topic_0: pkg.PRICE_UPDATED_TOPIC_0,
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1, timestamp: sim.now, seq: 1 },
  });
  assert.equal(sim.dest.executionLog.length, 0);
  assert.equal(sim.rvm.lastSeq[CFG.watchedAsset] || 0, 0);
});

test("wrong emitter contract is ignored", () => {
  const sim = createSimulator(CFG);
  sim.react({
    chain_id: CFG.originChainId,
    _contract: "0xFAKEfeed",
    topic_0: pkg.PRICE_UPDATED_TOPIC_0,
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1, timestamp: sim.now, seq: 1 },
  });
  assert.equal(sim.dest.executionLog.length, 0);
});

test("wrong topic_0 is ignored", () => {
  const sim = createSimulator(CFG);
  sim.react({
    chain_id: CFG.originChainId,
    _contract: sim.config.originFeed,
    topic_0: "OtherEvent()",
    topic_1: CFG.watchedAsset,
    data: { priceE8: 1, timestamp: sim.now, seq: 1 },
  });
  assert.equal(sim.dest.executionLog.length, 0);
});

test("unwatched asset is ignored when watchedAsset is set", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(100e8, { asset: "0xOTHERasset" });
  assert.equal(sim.dest.executionLog.length, 0);
});

test("wildcard watchedAsset accepts any asset", () => {
  const sim = createSimulator({ ...CFG, watchedAsset: null });
  sim.emitTick(100e8, { asset: "0xANY" });
  assert.equal(sim.dest.executionLog.length, 1);
});

test("paused sentinel drops events before react", () => {
  const sim = createSimulator(CFG);
  sim.pauseSentinel();
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => t.stage === "delivery" && !t.ok));
});

test("resumed sentinel resumes firing", () => {
  const sim = createSimulator(CFG);
  sim.pauseSentinel();
  sim.resumeSentinel();
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.length, 1);
});

test("paused vault rejects an authentic callback", () => {
  const sim = createSimulator(CFG);
  sim.pauseVault();
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => t.stage === "vault" && /paused/.test(t.detail)));
});

test("disarmed vault rejects an authentic callback", () => {
  const sim = createSimulator(CFG);
  sim.disarmGuardrail();
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => /NotArmed/.test(t.detail)));
});

test("vault re-verifies: TP action at SL price is rejected", () => {
  const sim = createSimulator(CFG);
  const ok = sim.deliverCallback(CFG.callbackProxy, CFG.deployerRvmId, {
    action: ACTION_TAKE_PROFIT, asset: CFG.watchedAsset, priceE8: 1700e8, seq: 1,
  });
  assert.equal(ok, false);
  assert.ok(sim.trace.some((t) => /PriceNotBreached/.test(t.detail)));
});

test("forged callback from non-proxy sender is rejected", () => {
  const sim = createSimulator(CFG);
  sim.forgeCallback("0xATTACKER", CFG.deployerRvmId, {
    action: 1, asset: CFG.watchedAsset, priceE8: 1, seq: 99,
  });
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => /not the callback proxy/.test(t.detail)));
});

test("forged callback with wrong rvm id is rejected", () => {
  const sim = createSimulator(CFG);
  sim.forgeCallback(CFG.callbackProxy, "0xNOTdeployer", {
    action: 1, asset: CFG.watchedAsset, priceE8: 1, seq: 99,
  });
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => /rvmIdOnly/.test(t.label)));
});

test("duplicate seq at vault layer is rejected", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8); // seq 1 executes
  const ok = sim.deliverCallback(CFG.callbackProxy, CFG.deployerRvmId, {
    action: 1, asset: CFG.watchedAsset, priceE8: 100e8, seq: 1,
  });
  assert.equal(ok, false);
  assert.ok(sim.trace.some((t) => /DuplicateExecution/.test(t.detail)));
});

test("deposit credits equity, withdraw debits it", () => {
  const sim = createSimulator(CFG);
  const base = sim.dest.equityWei;
  sim.deposit(500000);
  assert.equal(sim.dest.equityWei, base + 500000);
  sim.withdraw(200000);
  assert.equal(sim.dest.equityWei, base + 300000);
});

test("deposit after protection raises actual exposure and stop-loss moves only exposed equity", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(3300e8);
  sim.tickTime(61);
  sim.deposit(500000);
  assert.equal(sim.dest.equityWei, 1000000);
  assert.equal(sim.dest.protectedWei, 500000);
  assert.equal(sim.dest.exposureBps, 6666);
  sim.emitTick(1700e8);
  assert.equal(sim.dest.executionLog.at(-1).moved, 1000000);
  assert.equal(sim.dest.equityWei, 0);
  assert.equal(sim.dest.protectedWei, 1500000);
});

test("withdraw beyond equity is rejected", () => {
  const sim = createSimulator(CFG);
  const ok = sim.withdraw(sim.dest.equityWei + 1);
  assert.equal(ok, false);
});

test("bad action code at vault is rejected", () => {
  const sim = createSimulator(CFG);
  const ok = sim.deliverCallback(CFG.callbackProxy, CFG.deployerRvmId, {
    action: 7, asset: CFG.watchedAsset, priceE8: 1, seq: 1,
  });
  assert.equal(ok, false);
  assert.ok(sim.trace.some((t) => /BadAction/.test(t.detail)));
});

test("callback gas limit constant matches contract (700000)", () => {
  assert.equal(CALLBACK_GAS_LIMIT, 700000);
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  assert.ok(sim.trace.some((t) => /gas=700000/.test(t.detail)));
});

test("equity curve records points with exposure", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(2500e8);
  sim.emitTick(1700e8);
  const curve = sim.equityCurve();
  assert.ok(curve.length >= 3);
  const last = curve[curve.length - 1];
  assert.equal(last.exposureBps, 0);
});

test("random walk is deterministic for a fixed seed", () => {
  const a = createSimulator({ ...CFG, seed: 123 });
  const b = createSimulator({ ...CFG, seed: 123 });
  const la = a.randomWalk(10);
  const lb = b.randomWalk(10);
  assert.equal(la, lb);
});

test("different seeds produce different walks", () => {
  const a = createSimulator({ ...CFG, seed: 1 });
  const b = createSimulator({ ...CFG, seed: 2 });
  assert.notEqual(a.randomWalk(15), b.randomWalk(15));
});

test("random walk prices stay positive", () => {
  const sim = createSimulator({ ...CFG, seed: 99 });
  const last = sim.randomWalk(40, { volE8: 50000000000 });
  assert.ok(last > 0);
});

test("armGuardrail updates thresholds and re-enables", () => {
  const sim = createSimulator(CFG);
  sim.disarmGuardrail();
  sim.armGuardrail(1000e8, 4000e8);
  assert.equal(sim.dest.guard.stopLossE8, 1000e8);
  assert.equal(sim.dest.guard.armed, true);
  sim.emitTick(900e8);
  assert.equal(sim.dest.executionLog.length, 1);
});

test("trace entries are strictly ordered and timestamped", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  for (let i = 1; i < sim.trace.length; i++) {
    assert.ok(sim.trace[i].id > sim.trace[i - 1].id);
  }
  assert.ok(sim.trace.every((t) => t.t >= 1700000000));
});

test("stop-loss then take-profit both execute after cooldown", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(1700e8);
  sim.tickTime(61);
  sim.emitTick(4000e8);
  assert.equal(sim.dest.executionLog.length, 2);
  assert.equal(sim.dest.executionLog[1].action, ACTION_TAKE_PROFIT);
});


test("cooldown is independent per asset in wildcard mode", () => {
  const sim = createSimulator({ ...CFG, watchedAsset: null, cooldownSec: 60 });
  sim.emitTick(1700e8, { asset: "0xAAA", dt: 1 });
  sim.emitTick(1600e8, { asset: "0xBBB", dt: 2 });
  assert.equal(sim.dest.executionLog.length, 2);
  assert.ok(sim.rvm.lastFiredAt["0xAAA"] > 0);
  assert.ok(sim.rvm.lastFiredAt["0xBBB"] > 0);
});

test("same asset cooldown remains strict", () => {
  const sim = createSimulator({ ...CFG, watchedAsset: null, cooldownSec: 60 });
  sim.emitTick(1700e8, { asset: "0xAAA", dt: 1 });
  sim.emitTick(1600e8, { asset: "0xAAA", dt: 2 });
  assert.equal(sim.dest.executionLog.length, 1);
});

test("zero price tick is rejected at the origin boundary", () => {
  const sim = createSimulator(CFG);
  sim.emitTick(0);
  assert.equal(sim.dest.executionLog.length, 0);
  assert.ok(sim.trace.some((t) => t.stage === "origin" && !t.ok && /zero price/.test(t.detail)));
});

test("inverted thresholds are rejected when arming", () => {
  const sim = createSimulator(CFG);
  const ok = sim.armGuardrail(3200e8, 1800e8);
  assert.equal(ok, false);
  assert.ok(sim.trace.some((t) => /inverted thresholds/.test(t.detail)));
});

test("classifyPrice uses the inclusive react() boundaries", () => {
  const { classifyPrice } = pkg;
  assert.equal(classifyPrice(1800e8, 1800e8, 3200e8), "stop-loss");
  assert.equal(classifyPrice(1800e8 + 1, 1800e8, 3200e8), "band");
  assert.equal(classifyPrice(3200e8, 1800e8, 3200e8), "take-profit");
  assert.equal(classifyPrice(3200e8 - 1, 1800e8, 3200e8), "band");
  assert.equal(classifyPrice(0, 1800e8, 3200e8), "invalid");
  assert.equal(classifyPrice(1e8, 0, 3200e8), "band");
  assert.equal(classifyPrice(9999e8, 1800e8, 0), "band");
});

test("classifyPrice agrees with the action react() fires across the slider range", () => {
  for (let usd = 500; usd <= 4500; usd += 25) {
    const sim = createSimulator(CFG);
    const p = usd * 1e8;
    const zone = sim.classifyPrice(p);
    sim.emitTick(p);
    const rec = sim.dest.executionLog[0];
    if (zone === "band") assert.equal(rec, undefined, `no execution expected at ${usd}`);
    else assert.equal(rec.action, zone === "stop-loss" ? ACTION_STOP_LOSS : ACTION_TAKE_PROFIT, `action at ${usd}`);
  }
});


test("paused vault rejects deposits exactly like the contract receive path", () => {
  const sim = createSimulator(CFG);
  sim.pauseVault();
  const before = sim.dest.equityWei;
  assert.equal(sim.deposit(1000), false);
  assert.equal(sim.dest.equityWei, before);
  assert.match(sim.trace.at(-1).detail, /vault paused/);
});

test("huge cooldown suppresses without addition overflow semantics", () => {
  const sim = createSimulator({ ...CFG, cooldownSec: Number.MAX_SAFE_INTEGER });
  sim.emitTick(1700e8, { dt: 1 });
  sim.emitTick(1600e8, { dt: 10 });
  assert.equal(sim.dest.executionLog.length, 1);
  assert.ok(sim.trace.some((t) => /cooldown active/.test(t.detail)));
});

test("UI exit label uses exact zero exposed equity, not rounded zero exposure", () => {
  assert.equal(typeof pkg.vaultHeadlineState, "function", "shared UI headline helper missing");
  const oneWeiState = pkg.vaultHeadlineState({
    paused: false,
    guard: { armed: true },
    equityWei: 1,
    protectedWei: 999999,
    exposureBps: 0,
  }, true);
  assert.equal(oneWeiState.label, "Guarded");
  assert.notEqual(oneWeiState.label, "Exited");
  const zeroWeiState = pkg.vaultHeadlineState({
    paused: false,
    guard: { armed: true },
    equityWei: 0,
    protectedWei: 1000000,
    exposureBps: 0,
  }, true);
  assert.equal(zeroWeiState.label, "Exited");
  const html = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8");
  const simulatorSource = fs.readFileSync(new URL("../web/simulator.js", import.meta.url), "utf8");
  assert.match(html, /vaultHeadlineState/);
  assert.match(simulatorSource, /equityWei === 0/);
  assert.equal(html.includes('sim.dest.exposureBps === 0 ? ["sig", "Exited"]'), false);
});

test("UI labels protectedWei as cumulative protected transfers", () => {
  const html = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8");
  assert.match(html, /Cumulative protected transfers/);
  assert.equal(html.includes("Protected reserve wei"), false);
});

test("README qualifies the simulator as a successful-transfer demo model", () => {
  const readme = fs.readFileSync(new URL("../README.md", import.meta.url), "utf8");
  assert.equal(readme.includes("one-for-one"), false);
  assert.match(readme, /models successful transfers for the demo/i);
  assert.match(readme, /does not model balance shortfalls/i);
  assert.match(readme, /reserve rejection/i);
  assert.match(readme, /proxy fee debits/i);
});

test("README and UI frame exposure as vault accounting rather than an ETH price hedge", () => {
  const readme = fs.readFileSync(new URL("../README.md", import.meta.url), "utf8");
  const html = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8");
  assert.match(readme, /vault accounting ratio/i);
  assert.match(readme, /does not hedge ETH price declines/i);
  assert.match(readme, /realize market-value profit/i);
  assert.match(html, /Vault accounting exposure/);
  assert.match(html, /does not hedge ETH price declines/i);
  assert.match(html, /realize market-value profit/i);
});
