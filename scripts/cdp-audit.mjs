#!/usr/bin/env node
// Headless Chromium CDP audit for the ReactiveVault Sentinel simulator.
// Drives a real Chrome over --remote-debugging-pipe (no debug port, no
// shared browser): four viewports (desktop, laptop, tablet, mobile), real
// pointer events with an elementFromPoint hit test, console/exception capture,
// horizontal-overflow check, download interception to a tmp dir that is
// deleted on exit, and two screenshots written to docs/screenshots/.
//
// Usage: node scripts/cdp-audit.mjs [--url file:///...] [--out docs/screenshots]
// Exit 0 only when all checks pass.

import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve, dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const arg = (name, dflt) => {
  const i = process.argv.indexOf(name);
  return i !== -1 ? process.argv[i + 1] : dflt;
};
const PAGE_URL = arg("--url", pathToFileURL(resolve(ROOT, "index.html")).href);
const OUT_DIR = resolve(ROOT, arg("--out", "docs/screenshots"));
const WORK = mkdtempSync(join(tmpdir(), "reactive-l34-cdp-"));
const DL_DIR = join(WORK, "downloads");
const PROFILE = join(WORK, "profile");
mkdirSync(DL_DIR, { recursive: true });
mkdirSync(OUT_DIR, { recursive: true });

const CHROME_CANDIDATES = [
  process.env.CHROME_PATH,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "chromium",
  "google-chrome",
].filter(Boolean);

function findChrome() {
  for (const c of CHROME_CANDIDATES) if (c.includes("/") ? existsSync(c) : true) return c;
  return CHROME_CANDIDATES[0];
}

class PipeCdp {
  constructor(chromePath) {
    this.id = 0;
    this.pending = new Map();
    this.events = [];
    this.stderrBuf = "";
    const args = [
      "--headless=new",
      "--mute-audio",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-gpu",
      "--remote-debugging-pipe",
      `--user-data-dir=${PROFILE}`,
    ];
    this.child = spawn(chromePath, args, {
      stdio: ["ignore", "ignore", "pipe", "pipe", "pipe"],
    });
    this.child.stderr.on("data", (d) => {
      this.stderrBuf += d.toString();
      if (this.stderrBuf.length > 20000) this.stderrBuf = this.stderrBuf.slice(-20000);
    });
    this.buf = Buffer.alloc(0);
    this.child.stdio[4].on("data", (d) => {
      this.buf = Buffer.concat([this.buf, d]);
      let idx;
      while ((idx = this.buf.indexOf(0)) !== -1) {
        const chunk = this.buf.subarray(0, idx);
        this.buf = this.buf.subarray(idx + 1);
        if (!chunk.length) continue;
        let msg;
        try { msg = JSON.parse(chunk.toString("utf8")); } catch { continue; }
        this.onMessage(msg);
      }
    });
    this.exit = new Promise((r) => this.child.on("exit", r));
  }
  onMessage(msg) {
    if (msg.id != null && this.pending.has(msg.id)) {
      const { resolve: res, reject: rej } = this.pending.get(msg.id);
      this.pending.delete(msg.id);
      if (msg.error) rej(new Error(`${msg.error.message} (${msg.error.code})`));
      else res(msg.result);
    } else if (msg.method) {
      this.events.push(msg);
      const waiters = this.eventWaiters?.get(msg.method);
      if (waiters) { this.eventWaiters.delete(msg.method); for (const w of waiters) w(msg); }
    }
  }
  send(method, params = {}, sessionId, timeoutMs = 30000) {
    const id = ++this.id;
    const msg = { id, method, params };
    if (sessionId) msg.sessionId = sessionId;
    const payload = JSON.stringify(msg) + "\0";
    return new Promise((res, rej) => {
      this.pending.set(id, { resolve: res, reject: rej });
      const t = setTimeout(() => {
        if (this.pending.delete(id)) rej(new Error(`timeout ${method}`));
      }, timeoutMs);
      const orig = this.pending.get(id);
      this.pending.set(id, {
        resolve: (v) => { clearTimeout(t); res(v); },
        reject: (e) => { clearTimeout(t); rej(e); },
      });
      this.child.stdio[3].write(payload);
    });
  }
  waitEvent(method, timeoutMs = 30000) {
    const hit = this.events.find((e) => e.method === method);
    if (hit) return Promise.resolve(hit);
    this.eventWaiters = this.eventWaiters || new Map();
    return new Promise((res, rej) => {
      const list = this.eventWaiters.get(method) || [];
      list.push(res);
      this.eventWaiters.set(method, list);
      setTimeout(() => rej(new Error(`timeout waiting ${method}`)), timeoutMs);
    });
  }
  async eval(sessionId, expr) {
    const r = await this.send("Runtime.evaluate", { expression: expr, returnByValue: true }, sessionId);
    if (r.exceptionDetails) throw new Error("eval failed: " + JSON.stringify(r.exceptionDetails).slice(0, 300));
    return r.result.value;
  }
  close() {
    try { this.child.kill("SIGKILL"); } catch {}
  }
}

async function realClick(cdp, sessionId, selector) {
  const box = await cdp.eval(sessionId, `(() => { const e = document.querySelector(${JSON.stringify(selector)}); if (!e) return null;
    e.scrollIntoView({ block: "center" }); const r = e.getBoundingClientRect(); const x = r.left + r.width/2, y = r.top + r.height/2;
    const h = document.elementFromPoint(x, y); return { x, y, hit: !!h && (h === e || e.contains(h)) }; })()`);
  if (!box) throw new Error(`no element ${selector}`);
  if (!box.hit) throw new Error(`${selector} is covered at its center point`);
  for (const type of ["mousePressed", "mouseReleased"]) {
    await cdp.send("Input.dispatchMouseEvent", {
      type, x: box.x, y: box.y, button: "left", clickCount: 1,
    }, sessionId);
  }
  return box;
}

async function audit() {
  const chrome = findChrome();
  console.log(`chrome: ${chrome}`);
  const cdp = new PipeCdp(chrome);
  const failures = [];
  const consoleErrors = [];
  const exceptions = [];

  try {
    await cdp.send("Target.setDiscoverTargets", { discover: true });
    await cdp.send("Browser.setDownloadBehavior", { behavior: "allow", downloadPath: DL_DIR });
    const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    await cdp.send("Runtime.enable", {}, sessionId);
    await cdp.send("Page.enable", {}, sessionId);
    await cdp.send("Log.enable", {}, sessionId);

    const views = [
      { name: "desktop-1440x900", width: 1440, height: 900, mobile: false, shot: true },
      { name: "laptop-1100x800", width: 1100, height: 800, mobile: false, shot: false },
      { name: "tablet-768x1024", width: 768, height: 1024, mobile: false, shot: false },
      { name: "mobile-390x844", width: 390, height: 844, mobile: true, shot: true },
    ];
    let shotIx = 0;
    for (const v of views) {
      await cdp.send("Emulation.setDeviceMetricsOverride", {
        width: v.width, height: v.height, deviceScaleFactor: 1, mobile: v.mobile,
      }, sessionId);
      const loaded = cdp.waitEvent("Page.loadEventFired", 20000);
      await cdp.send("Page.navigate", { url: PAGE_URL }, sessionId);
      await loaded;
      await new Promise((r) => setTimeout(r, 400));

      const metrics = await cdp.eval(sessionId, `(() => ({ sw: document.documentElement.scrollWidth, iw: window.innerWidth, errors: window.__errs || 0 }))()`);
      if (metrics.sw > metrics.iw) failures.push(`${v.name}: horizontal overflow ${metrics.sw} > ${metrics.iw}`);
      else console.log(`ok ${v.name}: no horizontal overflow (${metrics.sw} <= ${metrics.iw})`);

      // Real pointer events on the primary controls.
      await realClick(cdp, sessionId, "#btnSL");
      await new Promise((r) => setTimeout(r, 200));
      await realClick(cdp, sessionId, "#btnEmit");
      await new Promise((r) => setTimeout(r, 200));
      const traceCount = await cdp.eval(sessionId, `document.querySelectorAll('#trace .tr').length`);
      if (traceCount < 3) failures.push(`${v.name}: trace did not record cross-chain stages (${traceCount})`);
      else console.log(`ok ${v.name}: trace recorded ${traceCount} stages after real clicks`);
      const recCount = await cdp.eval(sessionId, `document.getElementById('d-rec').textContent`);
      console.log(`   vault records after SL breach click: ${recCount}`);

      if (!v.shot) continue;
      await cdp.eval(sessionId, "window.scrollTo(0, 0)");
      await new Promise((r) => setTimeout(r, 650));
      const shot = await cdp.send("Page.captureScreenshot", { format: "png" }, sessionId);
      const file = join(OUT_DIR, `simulator-${v.width}x${v.height}.png`);
      writeFileSync(file, Buffer.from(shot.data, "base64"));
      console.log(`ok ${v.name}: screenshot -> ${file}`);
      shotIx++;
    }

    // Console errors / uncaught exceptions captured during the whole run.
    for (const e of cdp.events) {
      if (e.method === "Runtime.consoleAPICalled" && (e.params.type === "error" || e.params.type === "assert")) {
        consoleErrors.push(JSON.stringify(e.params.args).slice(0, 200));
      }
      if (e.method === "Runtime.exceptionThrown") exceptions.push(JSON.stringify(e.params).slice(0, 200));
      if (e.method === "Log.entryAdded" && e.params.entry.level === "error") {
        consoleErrors.push(e.params.entry.text?.slice(0, 200) || "log error");
      }
    }
    if (consoleErrors.length) failures.push(`console errors: ${consoleErrors.join(" | ")}`);
    if (exceptions.length) failures.push(`uncaught exceptions: ${exceptions.join(" | ")}`);
    if (shotIx !== 2) failures.push(`expected 2 screenshots, got ${shotIx}`);
  } catch (e) {
    failures.push(`audit crashed: ${e.message}`);
  } finally {
    cdp.close();
    await cdp.exit;
  }

  const dlFiles = readdirSync(DL_DIR);
  console.log(`downloads dir (${DL_DIR}): ${dlFiles.length} file(s)`);
  const homeDl = `${process.env.HOME}/Downloads`;
  console.log("NOTE: audit writes nothing to ~/Downloads; downloads route to the tmp dir above, removed now.");
  rmSync(WORK, { recursive: true, force: true });

  if (failures.length) {
    console.log("\nCDP AUDIT FAIL");
    for (const f of failures) console.log(`  FAIL ${f}`);
    if (cdp.stderrBuf.trim()) console.log("chrome stderr tail:", cdp.stderrBuf.slice(-400));
    process.exit(1);
  }
  console.log("\nCDP AUDIT PASS: 0 console errors, 0 exceptions, 0 overflow, 2 screenshots");
  process.exit(0);
}

audit();
