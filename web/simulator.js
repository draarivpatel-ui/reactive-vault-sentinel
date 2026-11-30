/* ReactiveVault Sentinel - interactive cross-chain event-flow simulator.
 *
 * Single source of truth for the browser UI (index.html) and the Node test
 * suite. The state machine mirrors the three contracts 1:1:
 *   OriginPriceFeed (origin) -> ReactiveVaultSentinel.react (ReactVM) ->
 *   callback proxy -> GuardedVaultCallback.executeGuardrail (destination).
 * Zero network calls; every check the real contracts run is reproduced here.
 */
(function (global, factory) {
  if (typeof module !== "undefined" && module.exports) {
    module.exports = factory();
  } else {
    global.SentinelSim = factory();
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  var PRICE_UPDATED_TOPIC_0 = "PriceUpdated(address,uint256,uint256,uint256)";
  var CALLBACK_GAS_LIMIT = 700000;
  var ACTION_STOP_LOSS = 1;
  var ACTION_TAKE_PROFIT = 2;
  var BPS_DENOMINATOR = 10000;

  function mulberry32(seed) {
    var a = seed >>> 0;
    return function () {
      a |= 0; a = (a + 0x6D2B79F5) | 0;
      var t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  // Headline vault state shared by the UI and regression tests. Exited means
  // exactly zero exposed equity, never merely exposure rounded down to 0 bps.
  function vaultHeadlineState(dest, subscriptionActive) {
    if (dest.paused) return { tone: "bad", label: "Paused" };
    if (!dest.guard || !dest.guard.armed) return { tone: "warn", label: "Disarmed" };
    if (!subscriptionActive) return { tone: "warn", label: "Sentinel halted" };
    if (dest.equityWei === 0) return { tone: "sig", label: "Exited" };
    return { tone: "ok", label: "Guarded" };
  }

  // Which guardrail a positive price trips, using the same inclusive comparisons
  // react() applies (stop-loss checked first). Read-only: drives UI readouts.
  function classifyPrice(priceE8, stopLossE8, takeProfitE8) {
    if (!(priceE8 > 0)) return "invalid";
    if (stopLossE8 > 0 && priceE8 <= stopLossE8) return "stop-loss";
    if (takeProfitE8 > 0 && priceE8 >= takeProfitE8) return "take-profit";
    return "band";
  }

  function createSimulator(config) {
    config = config || {};
    var sim = {
      config: {
        originChainId: config.originChainId || 84532,
        destinationChainId: config.destinationChainId || 84532,
        originFeed: config.originFeed || "0x0R1G1Nfeed",
        vaultCallback: config.vaultCallback || "0xVAULTcallback",
        watchedAsset: config.watchedAsset === null ? null : (config.watchedAsset || "0xASSETdemo"),
        deployerRvmId: config.deployerRvmId || "0xDEPLOYERrvm",
        callbackProxy: config.callbackProxy || "0x476F44b11F5C942c58f4c8E3d0300E5710743585",
        safeReserve: config.safeReserve || "0xSAFEreserve",
        stopLossE8: num(config.stopLossE8, 180000000000),
        takeProfitE8: num(config.takeProfitE8, 320000000000),
        cooldownSec: num(config.cooldownSec, 60)
      },
      now: 1_700_000_000,
      traceSeq: 0,
      // origin chain (OriginPriceFeed)
      origin: { seq: {}, latest: {}, ticks: [] },
      // reactive network copy (RN) + ReactVM copy (rvm)
      rn: { subscriptionActive: true },
      rvm: { lastSeq: {}, lastFiredAt: {}, lastStopLossAt: {}, fired: [] },
      // destination chain (GuardedVaultCallback)
      dest: {
        guard: { stopLossE8: 0, takeProfitE8: 0, armed: false },
        paused: false,
        equityWei: 0,
        protectedWei: 0,
        exposureBps: BPS_DENOMINATOR,
        lastSeq: {},
        executionLog: []
      },
      trace: [],
      equityHistory: []
    };
    sim.dest.guard = {
      stopLossE8: sim.config.stopLossE8,
      takeProfitE8: sim.config.takeProfitE8,
      armed: true
    };
    sim.rng = mulberry32(config.seed == null ? 42 : config.seed);

    function num(v, d) { return typeof v === "number" && isFinite(v) ? v : d; }
    function syncExposure() {
      var total = sim.dest.equityWei + sim.dest.protectedWei;
      sim.dest.exposureBps = total > 0 ? Math.floor((sim.dest.equityWei * BPS_DENOMINATOR) / total) : 0;
    }
    function stage(stage, ok, label, detail) {
      sim.trace.push({ id: ++sim.traceSeq, t: sim.now, stage: stage, ok: ok, label: label, detail: detail || "" });
      return ok;
    }
    function assetState(asset) {
      if (!sim.origin.seq[asset]) sim.origin.seq[asset] = 0;
      return sim.origin.seq;
    }

    sim.deposit = function (wei) {
      if (sim.dest.paused) return stage("dest", false, "deposit", "rejected: vault paused");
      if (!(wei > 0)) return stage("dest", false, "deposit", "zero amount rejected");
      sim.dest.equityWei += wei;
      syncExposure();
      return stage("dest", true, "deposit", "+" + wei + " wei, exposed equity=" + sim.dest.equityWei);
    };

    sim.armGuardrail = function (sl, tp) {
      if (!(sl > 0) && !(tp > 0)) return stage("dest", false, "armGuardrail", "both thresholds zero rejected");
      if (sl > 0 && tp > 0 && sl >= tp) return stage("dest", false, "armGuardrail", "inverted thresholds rejected");
      sim.dest.guard = { stopLossE8: sl, takeProfitE8: tp, armed: true };
      return stage("dest", true, "armGuardrail", "sl=" + sl + " tp=" + tp);
    };

    sim.disarmGuardrail = function () {
      sim.dest.guard.armed = false;
      return stage("dest", true, "disarmGuardrail", "armed=false");
    };

    sim.pauseVault = function () {
      sim.dest.paused = true;
      return stage("dest", true, "pause", "EmergencyPaused");
    };
    sim.unpauseVault = function () {
      sim.dest.paused = false;
      return stage("dest", true, "unpause", "unpaused");
    };

    sim.pauseSentinel = function () {
      sim.rn.subscriptionActive = false;
      return stage("reactive", true, "unsubscribe", "RN copy unsubscribed, event delivery halted");
    };
    sim.resumeSentinel = function () {
      sim.rn.subscriptionActive = true;
      return stage("reactive", true, "subscribe", "RN copy resubscribed");
    };

    sim.withdraw = function (wei) {
      if (!(wei > 0)) return stage("dest", false, "withdraw", "zero amount rejected");
      if (wei > sim.dest.equityWei) return stage("dest", false, "withdraw", "insufficient equity");
      sim.dest.equityWei -= wei;
      syncExposure();
      return stage("dest", true, "withdraw", "-" + wei + " wei, exposed equity=" + sim.dest.equityWei);
    };

    sim.tickTime = function (dtSec) {
      sim.now += num(dtSec, 1);
    };

    function equityPoint(event) {
      var p = { i: sim.equityHistory.length, t: sim.now, equity: sim.dest.equityWei, exposureBps: sim.dest.exposureBps, event: event || "" };
      sim.equityHistory.push(p);
      return p;
    }

    // Stage 1 + 2: origin feed emits, network delivers, ReactVM evaluates.
    sim.emitTick = function (priceE8, opts) {
      opts = opts || {};
      var asset = opts.asset || sim.config.watchedAsset;
      sim.tickTime(num(opts.dt, 1));
      var start = sim.trace.length;
      if (!(priceE8 > 0)) {
        stage("origin", false, "PriceUpdated", "zero price rejected");
        equityPoint("tick-invalid");
        return sim.trace.slice(start);
      }
      assetState(asset);
      sim.origin.seq[asset] += 1;
      var seq = opts.seq != null ? opts.seq : sim.origin.seq[asset];
      var log = {
        chain_id: sim.config.originChainId,
        _contract: opts.contract || sim.config.originFeed,
        topic_0: PRICE_UPDATED_TOPIC_0,
        topic_1: asset,
        data: { priceE8: priceE8, timestamp: sim.now, seq: seq }
      };
      stage("origin", true, "PriceUpdated", "asset=" + asset + " priceE8=" + priceE8 + " seq=" + seq);
      if (!sim.rn.subscriptionActive) {
        stage("delivery", false, "dropped", "subscription inactive: log never reaches ReactVM");
        equityPoint("tick-dropped");
        return sim.trace.slice(start);
      }
      stage("delivery", true, "delivered", "log record handed to ReactVM react()");
      sim.react(log);
      equityPoint("tick");
      return sim.trace.slice(start);
    };

    // Stage 3: the ReactVM copy of ReactiveVaultSentinel.
    sim.react = function (log) {
      if (log.topic_0 !== PRICE_UPDATED_TOPIC_0) return stage("reactive", false, "react", "topic_0 mismatch, ignored");
      if (log.chain_id !== sim.config.originChainId) return stage("reactive", false, "react", "chain_id mismatch, ignored");
      if (log._contract !== sim.config.originFeed) return stage("reactive", false, "react", "contract mismatch, ignored");
      var asset = log.topic_1;
      if (sim.config.watchedAsset && asset !== sim.config.watchedAsset) {
        return stage("reactive", false, "react", "unwatched asset, ignored");
      }
      var d = log.data;
      if (d.seq <= (sim.rvm.lastSeq[asset] || 0)) {
        return stage("reactive", false, "react", "replay rejected: seq " + d.seq + " <= " + (sim.rvm.lastSeq[asset] || 0) + " for " + asset);
      }
      sim.rvm.lastSeq[asset] = d.seq;
      var action = 0;
      if (sim.config.stopLossE8 > 0 && d.priceE8 <= sim.config.stopLossE8) action = ACTION_STOP_LOSS;
      else if (sim.config.takeProfitE8 > 0 && d.priceE8 >= sim.config.takeProfitE8) action = ACTION_TAKE_PROFIT;
      if (action === 0) return stage("reactive", true, "react", "no guardrail breached, no callback");
      var lastForAction = action === ACTION_STOP_LOSS
        ? (sim.rvm.lastStopLossAt[asset] || 0)
        : (sim.rvm.lastFiredAt[asset] || 0);
      if (lastForAction !== 0) {
        if (sim.now < lastForAction || sim.now - lastForAction < sim.config.cooldownSec) {
          return stage("reactive", false, "react", "cooldown active for " + asset + ", callback suppressed");
        }
      }
      if (action === ACTION_STOP_LOSS) sim.rvm.lastStopLossAt[asset] = sim.now;
      sim.rvm.lastFiredAt[asset] = sim.now;
      var payload = { fn: "executeGuardrail(address,uint8,address,uint256,uint256)", action: action, asset: asset, priceE8: d.priceE8, seq: d.seq };
      stage("reactive", true, "Callback emitted", "dest=" + sim.config.destinationChainId + " gas=" + CALLBACK_GAS_LIMIT + " action=" + action + " seq=" + d.seq);
      return sim.deliverCallback(sim.config.callbackProxy, sim.config.deployerRvmId, payload);
    };

    // Stage 4 + 5: callback proxy delivers; destination vault verifies + executes.
    sim.deliverCallback = function (sender, rvmId, payload) {
      if (sender !== sim.config.callbackProxy) {
        return stage("callback", false, "authorizedSenderOnly", "rejected: msg.sender is not the callback proxy");
      }
      stage("callback", true, "authorizedSenderOnly", "proxy " + sender + " accepted");
      if (rvmId !== sim.config.deployerRvmId) {
        return stage("callback", false, "rvmIdOnly", "rejected: injected id " + rvmId + " != bound " + sim.config.deployerRvmId);
      }
      stage("callback", true, "rvmIdOnly", "rvm id bound to sentinel deployer");
      return sim.executeGuardrail(rvmId, payload.action, payload.asset, payload.priceE8, payload.seq);
    };

    // Direct-forgery probe used by the UI security demo and Node tests.
    sim.forgeCallback = function (sender, rvmId, payload) {
      stage("callback", true, "forge attempt", "sender=" + sender + " rvmId=" + rvmId);
      return sim.deliverCallback(sender, rvmId, payload);
    };

    sim.executeGuardrail = function (rvmId, action, asset, priceE8, seq) {
      var g = sim.dest;
      if (g.paused) return stage("vault", false, "executeGuardrail", "rejected: vault paused");
      if (action !== ACTION_STOP_LOSS && action !== ACTION_TAKE_PROFIT) {
        return stage("vault", false, "executeGuardrail", "BadAction " + action);
      }
      if (!g.guard.armed) return stage("vault", false, "executeGuardrail", "NotArmed");
      if (seq <= (g.lastSeq[asset] || 0)) return stage("vault", false, "executeGuardrail", "DuplicateExecution seq=" + seq);
      if (action === ACTION_STOP_LOSS && !(g.guard.stopLossE8 > 0 && priceE8 <= g.guard.stopLossE8)) {
        return stage("vault", false, "executeGuardrail", "PriceNotBreached: " + priceE8 + " > sl " + g.guard.stopLossE8);
      }
      if (action === ACTION_TAKE_PROFIT && !(g.guard.takeProfitE8 > 0 && priceE8 >= g.guard.takeProfitE8)) {
        return stage("vault", false, "executeGuardrail", "PriceNotBreached: " + priceE8 + " < tp " + g.guard.takeProfitE8);
      }
      g.lastSeq[asset] = seq;
      var before = g.exposureBps;
      var exposedBefore = g.equityWei;
      var moved = action === ACTION_STOP_LOSS ? exposedBefore : exposedBefore - Math.floor(exposedBefore / 2);
      g.equityWei = exposedBefore - moved;
      g.protectedWei += moved;
      syncExposure();
      var after = g.exposureBps;
      var rec = { action: action, asset: asset, priceE8: priceE8, seq: seq, t: sim.now, before: before, after: after, moved: moved };
      g.executionLog.push(rec);
      stage("vault", true, action === ACTION_STOP_LOSS ? "StopLossExecuted" : "TakeProfitExecuted",
        "exposure " + before + " -> " + after + " bps, moved " + moved + " wei from exposed vault to safeReserve " + sim.config.safeReserve + ", record #" + (g.executionLog.length - 1));
      return true;
    };

    sim.randomWalk = function (n, opts) {
      opts = opts || {};
      var asset = sim.config.watchedAsset;
      var last = sim.origin.latest[asset] || (opts.startE8 || 250000000000);
      for (var i = 0; i < n; i++) {
        var drift = (sim.rng() - 0.5) * 2 * (opts.volE8 || 4000000000);
        last = Math.max(1, Math.round(last + drift));
        sim.emitTick(last, { asset: asset, dt: opts.dt || 5 });
        sim.origin.latest[asset] = last;
      }
      return last;
    };

    sim.classifyPrice = function (priceE8) {
      return classifyPrice(priceE8, sim.config.stopLossE8, sim.config.takeProfitE8);
    };
    sim.equityCurve = function () { return sim.equityHistory.slice(); };
    sim.reset = function () { return createSimulator(sim.config); };
    sim.deposit(1000000); // seed demo equity as a first trace entry
    equityPoint("init");
    return sim;
  }

  return {
    createSimulator: createSimulator,
    classifyPrice: classifyPrice,
    vaultHeadlineState: vaultHeadlineState,
    PRICE_UPDATED_TOPIC_0: PRICE_UPDATED_TOPIC_0,
    CALLBACK_GAS_LIMIT: CALLBACK_GAS_LIMIT,
    ACTION_STOP_LOSS: ACTION_STOP_LOSS,
    ACTION_TAKE_PROFIT: ACTION_TAKE_PROFIT,
    BPS_DENOMINATOR: BPS_DENOMINATOR
  };
});
