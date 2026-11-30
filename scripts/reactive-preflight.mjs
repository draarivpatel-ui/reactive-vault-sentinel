#!/usr/bin/env node
// ReactiveVault Sentinel - turnkey preflight check for the Reactive Omni
// Buildathon demo. Probes live testnet RPCs, checks local tooling, validates
// .env WITHOUT printing secret values, then prints the exact deploy,
// trigger and verify commands. Exit 0 only when every check passes.
//
// Usage: node scripts/reactive-preflight.mjs [--offline] [--env <path>]
//   --offline  skip all network probes (CI / sandbox friendly)

import { readFileSync, existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { resolve, dirname, relative, isAbsolute } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export const CHAINS = {
  lasna: { name: "Reactive Lasna", chainId: 5318007, rpc: "https://lasna-rpc.rnk.dev" },
  baseSepolia: { name: "Base Sepolia", chainId: 84532, rpc: "https://sepolia.base.org" },
  unichainSepolia: { name: "Unichain Sepolia", chainId: 1301, rpc: "https://sepolia.unichain.org" },
};

export const CALLBACK_PROXIES = {
  84532: "0x476F44b11F5C942c58f4c8E3d0300E5710743585",
  1301: "0x775c9B990ADe401060B78D0e98684eEf8d2466C1",
};

const REQUIRED_ENV = ["PRIVATE_KEY", "DESTINATION_CHAIN_ID", "WATCHED_ASSET", "STOP_LOSS_E8", "TAKE_PROFIT_E8", "FUND_WEI"];
const PLACEHOLDER_HINTS = ["paste", "your-", "example", "xxx", "0x0000000000000000000000000000000000000000"];
const UINT256_MAX = (1n << 256n) - 1n;

export async function rpcPost(url, method, params = [], fetchImpl = fetch, timeoutMs = 12000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetchImpl(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
      signal: ctrl.signal,
    });
    const json = await res.json();
    if (json.error) throw new Error(json.error.message || "rpc error");
    return json.result;
  } finally {
    clearTimeout(timer);
  }
}

export function parseEnv(text) {
  const out = {};
  for (const line of text.split(/\r?\n/)) {
    const m = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$/);
    if (!m || m[1].startsWith("#")) continue;
    out[m[1]] = m[2].replace(/^["']|["']$/g, "");
  }
  return out;
}

export function looksPlaceholder(value) {
  const v = String(value).toLowerCase();
  return PLACEHOLDER_HINTS.some((h) => v.includes(h));
}

export function envDisplayPath(envPath, root) {
  const rel = relative(root, envPath);
  if (rel && !rel.startsWith("..") && !isAbsolute(rel)) return rel;
  return "custom env file";
}

export async function proxyHasCode(rpcUrl, proxy, fetchImpl = fetch) {
  const code = await rpcPost(rpcUrl, "eth_getCode", [proxy, "latest"], fetchImpl);
  return typeof code === "string" && /^0x[0-9a-fA-F]+$/.test(code) && code.length > 2;
}

// Returns {ok, problems[], notes[]} - never returns secret values.
export function validateEnv(env) {
  const problems = [];
  const notes = [];
  for (const key of REQUIRED_ENV) {
    if (!(key in env) || env[key] === "") {
      problems.push(`${key}: missing`);
    } else if (looksPlaceholder(env[key])) {
      problems.push(`${key}: still a placeholder`);
    } else {
      notes.push(`${key}: <set>`);
    }
  }
  if ("PRIVATE_KEY" in env && env.PRIVATE_KEY && !looksPlaceholder(env.PRIVATE_KEY)) {
    if (!/^0x[0-9a-fA-F]{64}$/.test(env.PRIVATE_KEY)) {
      problems.push("PRIVATE_KEY: present but not 0x-prefixed 64 hex chars");
    }
  }
  if ("WATCHED_ASSET" in env && env.WATCHED_ASSET && !looksPlaceholder(env.WATCHED_ASSET)) {
    if (!/^0x[0-9a-fA-F]{40}$/.test(env.WATCHED_ASSET)) problems.push("WATCHED_ASSET: not a 20-byte hex address");
  }
  const destId = Number(env.DESTINATION_CHAIN_ID);
  if (env.DESTINATION_CHAIN_ID && !(destId in CALLBACK_PROXIES)) {
    problems.push(`DESTINATION_CHAIN_ID ${destId || "?"}: no known Reactive callback proxy (supported: 84532, 1301)`);
  }
  const originId = Number(env.ORIGIN_CHAIN_ID || env.DESTINATION_CHAIN_ID);
  if ((env.ORIGIN_CHAIN_ID || env.DESTINATION_CHAIN_ID) && !(originId in CALLBACK_PROXIES)) {
    problems.push(`ORIGIN_CHAIN_ID ${originId || "?"}: unsupported demo origin chain (supported: 84532, 1301)`);
  }
  if ("CALLBACK_PROXY" in env && env.CALLBACK_PROXY && destId in CALLBACK_PROXIES) {
    if (env.CALLBACK_PROXY.toLowerCase() !== CALLBACK_PROXIES[destId].toLowerCase()) {
      problems.push(`CALLBACK_PROXY does not match the documented proxy for chain ${destId}`);
    }
  }
  for (const k of ["STOP_LOSS_E8", "TAKE_PROFIT_E8", "COOLDOWN_SEC"]) {
    if (env[k] && !/^[0-9]+$/.test(env[k])) problems.push(`${k}: not an integer`);
  }
  if ("FUND_WEI" in env && env.FUND_WEI !== "" && !looksPlaceholder(env.FUND_WEI)) {
    if (!/^[0-9]+$/.test(env.FUND_WEI)) {
      problems.push("FUND_WEI: not a uint256 integer");
    } else {
      const fundWei = BigInt(env.FUND_WEI);
      if (fundWei === 0n) problems.push("FUND_WEI: must be positive so the evidence run moves real vault equity");
      else if (fundWei > UINT256_MAX) problems.push("FUND_WEI: exceeds uint256");
    }
  }
  if (/^\d+$/.test(env.STOP_LOSS_E8 || "") && /^\d+$/.test(env.TAKE_PROFIT_E8 || "")) {
    const stopLoss = BigInt(env.STOP_LOSS_E8);
    const takeProfit = BigInt(env.TAKE_PROFIT_E8);
    if (stopLoss === 0n && takeProfit === 0n) {
      problems.push("STOP_LOSS_E8 and TAKE_PROFIT_E8 cannot both be 0; at least one guardrail leg must stay enabled");
    } else if (stopLoss !== 0n && takeProfit !== 0n && stopLoss >= takeProfit) {
      problems.push("STOP_LOSS_E8 must be below TAKE_PROFIT_E8 when both guardrail legs are enabled");
    }
  }
  if (env.PRIVATE_KEY && !looksPlaceholder(env.PRIVATE_KEY)) {
    notes.push("WARNING: confirm this is a TESTNET-ONLY key. Never deploy with a mainnet key.");
  }
  return { ok: problems.length === 0, problems, notes };
}

export function checkTools(execImpl) {
  const run = execImpl || ((cmd, args) => execFileSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim());
  const out = [];
  for (const tool of ["forge", "cast"]) {
    try {
      const v = run(tool, ["--version"]);
      out.push({ tool, ok: true, version: v.split("\n")[0] });
    } catch {
      out.push({ tool, ok: false, version: null });
    }
  }
  return out;
}

export function deployCommands(env) {
  const dest = Number(env.DESTINATION_CHAIN_ID) || 84532;
  const origin = Number(env.ORIGIN_CHAIN_ID || env.DESTINATION_CHAIN_ID) || dest;
  const rpcUrl = (id) => id === 1301 ? CHAINS.unichainSepolia.rpc : CHAINS.baseSepolia.rpc;
  const chainLabel = (id) => id === 84532 ? "Base Sepolia-specific" : id === 1301 ? "Unichain Sepolia-specific" : `chain ${id}-specific`;
  const destRpc = rpcUrl(dest);
  const originRpc = rpcUrl(origin);
  const lasnaRpc = CHAINS.lasna.rpc;
  const proxyRef = CALLBACK_PROXIES[dest] || "\"$CALLBACK_PROXY\"";
  const parseUint = (value) => (/^\d+$/.test(value || "") ? BigInt(value) : null);
  const stopThreshold = parseUint(env.STOP_LOSS_E8);
  const takeProfitThreshold = parseUint(env.TAKE_PROFIT_E8);
  const stopEnabled = stopThreshold !== null && stopThreshold !== 0n;
  const takeProfitEnabled = takeProfitThreshold !== null && takeProfitThreshold !== 0n;
  const stopTickPrice = stopEnabled
    ? (stopThreshold === 1n ? "1" : (stopThreshold - 1n).toString())
    : null;
  const takeProfitTickPrice = takeProfitEnabled ? takeProfitThreshold.toString() : null;
  const lines = [
    `# Load .env first so the cast commands below can use it: set -a; source .env; set +a`,
    `# Step 1 - origin feed on chain ${origin}, guarded vault on chain ${dest}`,
    `forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployOrigin()" --rpc-url ${originRpc} --broadcast -vvv`,
    `forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployDestination()" --rpc-url ${destRpc} --broadcast -vvv`,
    `#   paste the two printed addresses into .env as ORIGIN_FEED and VAULT_CALLBACK, then reload .env`,
    `#   vault funding check: both values below must be positive before the reserve prefund`,
    `cast call "$VAULT_CALLBACK" "equityWei()(uint256)" --rpc-url ${destRpc}`,
    `cast balance "$VAULT_CALLBACK" --rpc-url ${destRpc}`,
    `# Step 2 - ${chainLabel(dest)} callback-fee reserve prefund on chain ${dest} (0.0005 ETH example)`,
    `#   first confirm the selected proxy has contract code; empty 0x means the chain or proxy is wrong`,
    `cast code ${proxyRef} --rpc-url ${destRpc}`,
    `#   signer: --interactive hides the key prompt and keeps it out of process arguments; an encrypted keystore is also acceptable`,
    `cast send ${proxyRef} "depositTo(address)" "$VAULT_CALLBACK" --value 500000000000000 --rpc-url ${destRpc} --interactive`,
    `cast call ${proxyRef} "reserves(address)(uint256)" "$VAULT_CALLBACK" --rpc-url ${destRpc}`,
    `#   reserves output must be positive before any tick`,
    `# Step 3 - sentinel on Reactive Lasna (chain 5318007); the inline FUND_WEI override is the 0.2 lREACT sentinel budget`,
    `FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url ${lasnaRpc} -vvv`,
    `#   dry run above: confirm the simulated sentinel creation value is 200000000000000000 wei (0.2 lREACT), then broadcast`,
    `FUND_WEI=200000000000000000 forge script script/DeploySentinel.s.sol:DeploySentinel --sig "deployReactive()" --rpc-url ${lasnaRpc} --broadcast -vvv`,
    `#   copy the deployed sentinel address from the Lasna broadcast output, then run: export SENTINEL_ADDR=0x...`,
    `cast balance "$SENTINEL_ADDR" --rpc-url ${lasnaRpc}`,
    `cast call "$SENTINEL_ADDR" "subscriptionActive()(bool)" --rpc-url ${lasnaRpc}`,
    `#   sentinel balance must be positive and subscriptionActive must be true before arming`,
    `cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url ${lasnaRpc}`,
    `forge script script/DeploySentinel.s.sol:DeploySentinel --sig "armDestination()" --rpc-url ${destRpc} --broadcast -vvv`,
  ];

  if (takeProfitEnabled) {
    lines.push(
      `# Step 4 - ${chainLabel(origin)} take-profit tick first; search the printed origin tx hash at https://lasna.reactscan.net`,
      `TICK_PRICE_E8=${takeProfitTickPrice} forge script script/DeploySentinel.s.sol:DeploySentinel --sig "publishTick()" --rpc-url ${originRpc} --broadcast -vvv`,
      `#   open the reactive transaction from that search, inspect callback status and call tree, then open the destination receipt`,
      `#   evidence bar: the destination receipt must show ProtectedTransfer with amount greater than zero, not just a record count`,
      `cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url ${lasnaRpc}`,
      `cast call ${proxyRef} "debt(address)(uint256)" "$VAULT_CALLBACK" --rpc-url ${destRpc}`,
    );
  } else if (takeProfitThreshold === 0n) {
    lines.push(`# Step 4 - take-profit leg disabled because TAKE_PROFIT_E8=0; take-profit tick skipped`);
  } else {
    lines.push(`# Step 4 - take-profit tick not printed because TAKE_PROFIT_E8 is missing or invalid; fix preflight first`);
  }

  if (stopEnabled) {
    lines.push(
      `# Step 5 - ${chainLabel(origin)} stop-loss tick; stop-loss priority means no take-profit cooldown wait is needed`,
      `TICK_PRICE_E8=${stopTickPrice} forge script script/DeploySentinel.s.sol:DeploySentinel --sig "publishTick()" --rpc-url ${originRpc} --broadcast -vvv`,
      `#   search this second origin tx hash at https://lasna.reactscan.net, open the reactive transaction, then open the destination receipt`,
      `#   recordCount is supporting evidence only; verify a positive ProtectedTransfer amount in the callback receipt`,
      `cast call "$VAULT_CALLBACK" "recordCount()(uint256)" --rpc-url ${destRpc}`,
      `cast call ${proxyRef} "debt(address)(uint256)" "$VAULT_CALLBACK" --rpc-url ${destRpc}`,
      `cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url ${lasnaRpc}`,
    );
  } else if (stopThreshold === 0n) {
    lines.push(
      `# Step 5 - stop-loss leg disabled because STOP_LOSS_E8=0; stop-loss tick skipped`,
      `cast call "$VAULT_CALLBACK" "recordCount()(uint256)" --rpc-url ${destRpc}`,
      `cast call ${proxyRef} "debt(address)(uint256)" "$VAULT_CALLBACK" --rpc-url ${destRpc}`,
      `cast call 0x0000000000000000000000000000000000fffFfF "debt(address)(uint256)" "$SENTINEL_ADDR" --rpc-url ${lasnaRpc}`,
    );
  } else {
    lines.push(`# Step 5 - stop-loss tick not printed because STOP_LOSS_E8 is missing or invalid; fix preflight first`);
  }

  return lines;
}

export async function main(argv = process.argv.slice(2), deps = {}) {
  const offline = argv.includes("--offline") || deps.offline === true;
  const envIdx = argv.indexOf("--env");
  const root = deps.root || resolve(dirname(fileURLToPath(import.meta.url)), "..");
  const envPath = envIdx !== -1 ? resolve(argv[envIdx + 1]) : resolve(root, ".env");
  const fetchImpl = deps.fetchImpl || fetch;
  const log = deps.log || ((m) => console.log(m));
  let failures = 0;

  log("== ReactiveVault Sentinel preflight ==");

  log("\n[1] Tooling");
  for (const t of checkTools(deps.execImpl)) {
    if (t.ok) log(`  ok   ${t.tool}  ${t.version}`);
    else { log(`  FAIL ${t.tool} not found - install Foundry: https://getfoundry.sh`); failures++; }
  }

  log("\n[2] RPC probes" + (offline ? " (offline: skipped)" : ""));
  for (const key of Object.keys(CHAINS)) {
    const c = CHAINS[key];
    if (offline) { log(`  skip ${c.name} (${c.chainId})`); continue; }
    try {
      const [idHex, blockHex] = await Promise.all([
        rpcPost(c.rpc, "eth_chainId", [], fetchImpl),
        rpcPost(c.rpc, "eth_blockNumber", [], fetchImpl),
      ]);
      const id = parseInt(idHex, 16);
      const block = parseInt(blockHex, 16);
      if (id !== c.chainId) { log(`  FAIL ${c.name}: chainId ${id} != expected ${c.chainId}`); failures++; }
      else log(`  ok   ${c.name.padEnd(18)} chainId ${id}  block ${block}`);
    } catch (e) {
      log(`  FAIL ${c.name}: ${e.message}`); failures++;
    }
  }

  let envForCmds = {};
  let envReady = false;

  log("\n[3] .env validation (values never printed)");
  if (!existsSync(envPath)) {
    log(`  FAIL ${envDisplayPath(envPath, root)} missing - run: cp .env.example .env`); failures++;
  } else {
    envForCmds = parseEnv(readFileSync(envPath, "utf8"));
    const res = deps.envValidator ? deps.envValidator(envForCmds) : validateEnv(envForCmds);
    for (const n of res.notes) log(`  note ${n}`);
    for (const p of res.problems) { log(`  FAIL ${p}`); failures++; }
    envReady = res.ok;
    if (res.ok) log("  ok   .env ready for testnet deploy");
  }

  log("\n[4] Destination callback proxy code" + (offline ? " (offline: skipped)" : ""));
  if (offline) {
    log("  skip proxy code probe");
  } else if (!envReady) {
    log("  skip proxy code probe because .env validation did not pass");
  } else {
    const destId = Number(envForCmds.DESTINATION_CHAIN_ID);
    const proxy = envForCmds.CALLBACK_PROXY || CALLBACK_PROXIES[destId];
    const destRpc = destId === 1301 ? CHAINS.unichainSepolia.rpc : CHAINS.baseSepolia.rpc;
    try {
      if (await proxyHasCode(destRpc, proxy, fetchImpl)) {
        log(`  ok   callback proxy has contract code on chain ${destId}`);
      } else {
        log(`  FAIL callback proxy has no contract code on chain ${destId}`); failures++;
      }
    } catch (e) {
      log(`  FAIL callback proxy code probe: ${e.message}`); failures++;
    }
  }

  log("\n[5] Deploy + trigger + verify (run in order, testnet only)");
  for (const line of deployCommands(envForCmds)) log(`  ${line}`);

  log(`\n${failures === 0 ? "PREFLIGHT PASS" : "PREFLIGHT FAIL (" + failures + " problem(s))"}`);
  return failures;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().then((f) => process.exit(f === 0 ? 0 : 1)).catch((e) => { console.error(e); process.exit(1); });
}
