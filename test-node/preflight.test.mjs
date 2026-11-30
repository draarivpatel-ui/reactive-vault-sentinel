import { test } from "node:test";
import assert from "node:assert/strict";
import {
  CHAINS,
  CALLBACK_PROXIES,
  parseEnv,
  looksPlaceholder,
  validateEnv,
  deployCommands,
  rpcPost,
  proxyHasCode,
  envDisplayPath,
  checkTools,
  main,
} from "../scripts/reactive-preflight.mjs";

const FAKE_KEY = "0x" + "aa".repeat(32); // patterned fake test sentinel, not a real key
const GOOD_ENV = {
  PRIVATE_KEY: FAKE_KEY,
  DESTINATION_CHAIN_ID: "84532",
  WATCHED_ASSET: "0x0000000000000000000000000000000000000001",
  STOP_LOSS_E8: "180000000000",
  TAKE_PROFIT_E8: "320000000000",
  FUND_WEI: "1000000000000000",
  CALLBACK_PROXY: "0x476F44b11F5C942c58f4c8E3d0300E5710743585",
};

test("documented chain constants match live-verified values", () => {
  assert.equal(CHAINS.lasna.chainId, 5318007);
  assert.equal(CHAINS.baseSepolia.chainId, 84532);
  assert.equal(CHAINS.unichainSepolia.chainId, 1301);
  assert.equal(CHAINS.lasna.rpc, "https://lasna-rpc.rnk.dev");
});

test("callback proxy constants match live docs", () => {
  assert.equal(CALLBACK_PROXIES[84532], "0x476F44b11F5C942c58f4c8E3d0300E5710743585");
  assert.equal(CALLBACK_PROXIES[1301], "0x775c9B990ADe401060B78D0e98684eEf8d2466C1");
});

test("parseEnv handles comments, whitespace and quotes", () => {
  const env = parseEnv("# comment\nA = 1\nB='two'\nC=\"three\"\n\nD=x\n");
  assert.equal(env.A, "1");
  assert.equal(env.B, "two");
  assert.equal(env.C, "three");
  assert.equal(env.D, "x");
});

test("parseEnv ignores malformed lines", () => {
  const env = parseEnv("not a kv line\nGOOD=1\n=BAD\n");
  assert.equal(env.GOOD, "1");
  assert.equal(Object.keys(env).length, 1);
});

test("looksPlaceholder catches template values", () => {
  assert.equal(looksPlaceholder("paste-your-testnet-private-key"), true);
  assert.equal(looksPlaceholder("0x0000000000000000000000000000000000000000"), true);
  assert.equal(looksPlaceholder(FAKE_KEY), false);
});

test("validateEnv passes on a complete env", () => {
  const res = validateEnv(GOOD_ENV);
  assert.equal(res.ok, true);
  assert.equal(res.problems.length, 0);
});

test("validateEnv flags every missing required key", () => {
  const res = validateEnv({});
  assert.equal(res.ok, false);
  assert.ok(res.problems.length >= 5);
  assert.ok(res.problems.every((p) => /missing/.test(p)));
});

test("validateEnv flags placeholder private key without echoing it", () => {
  const res = validateEnv({ ...GOOD_ENV, PRIVATE_KEY: "paste-your-key" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /PRIVATE_KEY/.test(p)));
  assert.ok(res.problems.every((p) => !p.includes("paste-your-key")));
});

test("validateEnv rejects malformed private key shape", () => {
  const res = validateEnv({ ...GOOD_ENV, PRIVATE_KEY: "deadbeef" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /64 hex/.test(p)));
});

test("validateEnv rejects an unprefixed 64 hex private key", () => {
  const res = validateEnv({ ...GOOD_ENV, PRIVATE_KEY: FAKE_KEY.slice(2) });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /0x-prefixed 64 hex/.test(p)));
});

test("validateEnv rejects non-address WATCHED_ASSET", () => {
  const res = validateEnv({ ...GOOD_ENV, WATCHED_ASSET: "0x123" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /WATCHED_ASSET/.test(p)));
});

test("validateEnv rejects unknown destination chain", () => {
  const res = validateEnv({ ...GOOD_ENV, DESTINATION_CHAIN_ID: "999" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /callback proxy/.test(p)));
});

test("validateEnv accepts Unichain Sepolia destination", () => {
  const res = validateEnv({
    ...GOOD_ENV,
    DESTINATION_CHAIN_ID: "1301",
    CALLBACK_PROXY: "0x775c9B990ADe401060B78D0e98684eEf8d2466C1",
  });
  assert.equal(res.ok, true);
});

test("validateEnv rejects wrong proxy for declared chain", () => {
  const res = validateEnv({
    ...GOOD_ENV,
    DESTINATION_CHAIN_ID: "1301", // Unichain but Base proxy left in place
  });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /does not match/.test(p)));
});

test("validateEnv rejects non-numeric thresholds", () => {
  const res = validateEnv({ ...GOOD_ENV, STOP_LOSS_E8: "1.8k" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /STOP_LOSS_E8/.test(p)));
});

test("validateEnv rejects missing FUND_WEI before the demo can produce empty evidence", () => {
  const env = { ...GOOD_ENV };
  delete env.FUND_WEI;
  const res = validateEnv(env);
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /FUND_WEI: missing/.test(p)));
});

test("validateEnv rejects zero FUND_WEI", () => {
  const res = validateEnv({ ...GOOD_ENV, FUND_WEI: "0" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /FUND_WEI: must be positive/.test(p)));
});

test("validateEnv rejects nonnumeric FUND_WEI before forge does", () => {
  const res = validateEnv({ ...GOOD_ENV, FUND_WEI: "0.001 ether" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /FUND_WEI: not a uint256 integer/.test(p)));
});

test("validateEnv rejects FUND_WEI above uint256", () => {
  const res = validateEnv({ ...GOOD_ENV, FUND_WEI: (1n << 256n).toString() });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /exceeds uint256/.test(p)));
});

test("deployCommands emit the 3-step flow with correct sigs", () => {
  const cmds = deployCommands(GOOD_ENV);
  const joined = cmds.join("\n");
  assert.match(joined, /deployOrigin\(\)/);
  assert.match(joined, /deployDestination\(\)/);
  assert.match(joined, /deployReactive\(\)/);
  assert.match(joined, /armDestination\(\)/);
  assert.match(joined, /publishTick\(\)/);
  assert.match(joined, /https:\/\/sepolia\.base\.org/);
  assert.match(joined, /https:\/\/lasna-rpc\.rnk\.dev/);
  assert.equal(/\$[A-Z][A-Z0-9_]*_RPC/.test(joined), false);
});

test("deployCommands switches to the concrete Unichain RPC for chain 1301", () => {
  const cmds = deployCommands({ ...GOOD_ENV, DESTINATION_CHAIN_ID: "1301" });
  const joined = cmds.join("\n");
  assert.match(joined, /https:\/\/sepolia\.unichain\.org/);
  assert.equal(/\$[A-Z][A-Z0-9_]*_RPC/.test(joined), false);
});

test("deployCommands never embed secret values", () => {
  const cmds = deployCommands(GOOD_ENV).join("\n");
  assert.ok(!cmds.includes(FAKE_KEY));
});

test("deployCommands keeps private keys out of process arguments", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /--interactive/);
  assert.equal(joined.includes("--private-key"), false);
  assert.equal(joined.includes("$PRIVATE_KEY"), false);
});

test("deployCommands marks the default Base Sepolia commands as chain-specific", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /Base Sepolia-specific callback-fee reserve/);
  assert.match(joined, /Base Sepolia-specific take-profit tick/);
  assert.match(joined, /Base Sepolia-specific stop-loss tick/);
});

test("deployCommands prints vault reserve and sentinel funding verification", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /vault funding check/);
  assert.match(joined, /equityWei\(\)\(uint256\)/);
  assert.match(joined, /cast balance "\$VAULT_CALLBACK"/);
  assert.match(joined, /cast code 0x476F44b11F5C942c58f4c8E3d0300E5710743585/);
  assert.match(joined, /reserves output must be positive/);
  assert.match(joined, /cast balance "\$SENTINEL_ADDR"/);
  assert.match(joined, /subscriptionActive\(\)\(bool\)/);
  assert.match(joined, /sentinel balance must be positive and subscriptionActive must be true/);
});

test("deployCommands requires ReactScan receipt tracing and positive ProtectedTransfer evidence", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /https:\/\/lasna\.reactscan\.net/);
  assert.match(joined, /ProtectedTransfer with amount greater than zero/);
  assert.match(joined, /recordCount is supporting evidence only/);
  assert.equal(joined.includes("cast logs"), false);
});

test("deployCommands does not impose a take-profit cooldown wait before stop-loss", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /no take-profit cooldown wait is needed/);
  assert.equal(/wait at least/.test(joined), false);
});

test("rpcPost posts jsonrpc and returns result", async () => {
  let seen;
  const fakeFetch = async (url, opts) => {
    seen = { url, body: JSON.parse(opts.body) };
    return { json: async () => ({ jsonrpc: "2.0", id: 1, result: "0x14a34" }) };
  };
  const out = await rpcPost("https://example.test", "eth_chainId", [], fakeFetch);
  assert.equal(out, "0x14a34");
  assert.equal(seen.body.method, "eth_chainId");
});

test("rpcPost throws on rpc error object", async () => {
  const fakeFetch = async () => ({ json: async () => ({ error: { message: "boom" } }) });
  await assert.rejects(() => rpcPost("u", "eth_chainId", [], fakeFetch), /boom/);
});

test("rpcPost propagates network failure", async () => {
  const fakeFetch = async () => { throw new Error("conn refused"); };
  await assert.rejects(() => rpcPost("u", "eth_chainId", [], fakeFetch), /conn refused/);
});

test("proxyHasCode accepts a nonempty eth_getCode result", async () => {
  const fakeFetch = async () => ({ json: async () => ({ result: "0x6000" }) });
  assert.equal(await proxyHasCode("https://rpc.test", "0x0000000000000000000000000000000000000001", fakeFetch), true);
});

test("proxyHasCode rejects an empty eth_getCode result", async () => {
  const fakeFetch = async () => ({ json: async () => ({ result: "0x" }) });
  assert.equal(await proxyHasCode("https://rpc.test", "0x0000000000000000000000000000000000000001", fakeFetch), false);
});

test("envDisplayPath uses relative labels and hides machine paths", () => {
  assert.equal(envDisplayPath("/repo/.env", "/repo"), ".env");
  assert.equal(envDisplayPath("/outside/.env", "/repo"), "custom env file");
  assert.equal(envDisplayPath("/repo/nested/.env", "/repo"), "nested/.env");
});

test("checkTools reports versions from injected exec", () => {
  const tools = checkTools((cmd) => (cmd === "forge" ? "forge 1.10.0" : "cast 1.10.0"));
  assert.equal(tools.length, 2);
  assert.ok(tools.every((t) => t.ok));
});

test("checkTools reports missing tools without throwing", () => {
  const tools = checkTools(() => { throw new Error("not found"); });
  assert.ok(tools.every((t) => !t.ok));
});

test("main offline returns nonzero when .env missing and tools stubbed bad", async () => {
  const lines = [];
  const fails = await main(["--offline"], {
    root: "/nonexistent-root-xyz",
    execImpl: () => { throw new Error("no forge"); },
    log: (m) => lines.push(m),
  });
  assert.ok(fails > 0);
  const out = lines.join("\n");
  assert.match(out, /PREFLIGHT FAIL/);
  assert.match(out, /forge/);
  assert.match(out, /\.env missing/);
  assert.equal(out.includes("/nonexistent-root-xyz"), false);
});

test("main prints deploy commands section", async () => {
  const lines = [];
  await main(["--offline"], {
    root: "/nonexistent-root-xyz",
    execImpl: () => "forge 1.10.0",
    log: (m) => lines.push(m),
  });
  assert.match(lines.join("\n"), /deployOrigin\(\)/);
});

test("main never prints the private key value", async () => {
  const lines = [];
  const dir = await import("node:fs").then((fs) => fs.mkdtempSync("/tmp/rv-preflight-"));
  await import("node:fs").then((fs) =>
    fs.writeFileSync(`${dir}/.env`, `PRIVATE_KEY=${FAKE_KEY}\nDESTINATION_CHAIN_ID=84532\nWATCHED_ASSET=0x0000000000000000000000000000000000000001\nSTOP_LOSS_E8=1\nTAKE_PROFIT_E8=2\nFUND_WEI=1000000000000000\n`)
  );
  await main(["--offline"], {
    root: dir,
    execImpl: () => "forge 1.10.0",
    log: (m) => lines.push(m),
  });
  const out = lines.join("\n");
  assert.ok(!out.includes(FAKE_KEY), "private key value leaked into output");
  assert.match(out, /PRIVATE_KEY: <set>/);
  (await import("node:fs")).rmSync(dir, { recursive: true, force: true });
});

test("main offline reports pass only when env and tools are good", async () => {
  const fs = await import("node:fs");
  const dir = fs.mkdtempSync("/tmp/rv-preflight-");
  fs.writeFileSync(
    `${dir}/.env`,
    `PRIVATE_KEY=${FAKE_KEY}\nDESTINATION_CHAIN_ID=84532\nWATCHED_ASSET=0x0000000000000000000000000000000000000001\nSTOP_LOSS_E8=1\nTAKE_PROFIT_E8=2\nFUND_WEI=1000000000000000\nCALLBACK_PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585\n`
  );
  const lines = [];
  const fails = await main(["--offline"], {
    root: dir,
    execImpl: () => "forge 1.10.0",
    log: (m) => lines.push(m),
  });
  assert.equal(fails, 0);
  assert.match(lines.join("\n"), /PREFLIGHT PASS/);
  fs.rmSync(dir, { recursive: true, force: true });
});


test("validateEnv rejects inverted thresholds because the contracts reject them", () => {
  const res = validateEnv({ ...GOOD_ENV, STOP_LOSS_E8: "320000000000", TAKE_PROFIT_E8: "180000000000" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /below TAKE_PROFIT/.test(p)));
});

test("validateEnv rejects unsupported origin chain", () => {
  const res = validateEnv({ ...GOOD_ENV, ORIGIN_CHAIN_ID: "999" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /ORIGIN_CHAIN_ID/.test(p)));
});

test("deployCommands supports independent origin and destination chains", () => {
  const cmds = deployCommands({ ...GOOD_ENV, ORIGIN_CHAIN_ID: "1301", DESTINATION_CHAIN_ID: "84532" }).join("\n");
  assert.match(cmds, /origin feed on chain 1301, guarded vault on chain 84532/);
  assert.match(cmds, /deployOrigin\(\)" --rpc-url https:\/\/sepolia\.unichain\.org/);
  assert.match(cmds, /deployDestination\(\)" --rpc-url https:\/\/sepolia\.base\.org/);
  assert.match(cmds, /publishTick\(\)" --rpc-url https:\/\/sepolia\.unichain\.org/);
  assert.equal(/\$[A-Z][A-Z0-9_]*_RPC/.test(cmds), false);
});

test("simulator evidence surfaces have print cleanup while controls stay out of print", async () => {
  const fs = await import("node:fs");
  const html = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8");
  assert.match(html, /@media print\s*\{/);
  assert.match(html, /@media print\s*\{[\s\S]*button, input, select/);
  assert.match(html, /@media print\s*\{[\s\S]*overflow:\s*visible/);
});


test("deployCommands uses a concrete below-stop tick instead of shell env arithmetic", () => {
  const joined = deployCommands(GOOD_ENV).join("\n");
  assert.match(joined, /TICK_PRICE_E8=179999999999 forge script/);
  assert.equal(joined.includes("$((STOP_LOSS_E8"), false);
});

test(".env.example keeps CALLBACK_PROXY as an optional commented override", async () => {
  const fs = await import("node:fs");
  const text = fs.readFileSync(new URL("../.env.example", import.meta.url), "utf8");
  const active = text.split(/\r?\n/).filter((line) => /^\s*CALLBACK_PROXY\s*=/.test(line));
  assert.deepEqual(active, []);
  assert.match(text, /optional override/i);
});

test("validateEnv rejects malformed cooldown input before forge does", () => {
  const res = validateEnv({ ...GOOD_ENV, COOLDOWN_SEC: "60 seconds" });
  assert.equal(res.ok, false);
  assert.ok(res.problems.some((p) => /COOLDOWN_SEC/.test(p)));
});

test(".env.example and DEMO require positive vault funding for reserve-transfer evidence", async () => {
  const fs = await import("node:fs");
  const envText = fs.readFileSync(new URL("../.env.example", import.meta.url), "utf8");
  const demoText = fs.readFileSync(new URL("../DEMO.md", import.meta.url), "utf8");
  const activeFundLines = envText.split(/\r?\n/).filter((line) => /^FUND_WEI=/.test(line));
  assert.equal(activeFundLines.length, 1);
  const fundWei = BigInt(activeFundLines[0].slice("FUND_WEI=".length));
  assert.ok(fundWei > 0n, "FUND_WEI must be positive in the template");
  assert.match(envText, /1000000000000000/);
  assert.match(envText, /0\.001 ETH/);
  assert.match(demoText, /FUND_WEI/);
  assert.match(demoText, /positive vault funding/i);
  assert.match(demoText, /positive reserve transfer/i);
});
