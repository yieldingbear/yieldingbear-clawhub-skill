// End-to-end hook test: registers the plugin against a fake OpenClaw api,
// with a temp HOME and a stubbed fetch (no network).
import { after, before, describe, it } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const realFetch = globalThis.fetch;
const realEnv = { ...process.env };
let tmp;
let calls;
let plan = "free";

function stubFetch() {
  calls = [];
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), method: init.method || "GET", headers: init.headers || {}, body: init.body ? JSON.parse(init.body) : null });
    const json = (status, body) => ({ status, json: async () => body });
    if (String(url).endsWith("/models")) {
      return json(200, {
        yieldingbear: {
          data: [
            { id: "nvidia/nemotron-3.5-lightning", is_free: true },
            { id: "google/gemini-2.5-flash", is_free: false },
            { id: "anthropic/claude-sonnet-5", is_free: false },
          ],
        },
      });
    }
    if (String(url).endsWith("/plan")) {
      const auth = (init.headers || {}).Authorization || "";
      return auth.startsWith("Bearer grizzly_live_sk_") ? json(200, { tier: plan }) : json(401, {});
    }
    if (String(url).endsWith("/agent/options")) {
      return json(200, {
        recommended: "grizzly:high",
        options: [
          { id: "grizzly:high", eligible: true, routed_model: "anthropic/claude-sonnet-5", request_patch: { model: "yieldingbear/grizzly-max", routing: { tier: "high" } } },
        ],
      });
    }
    return json(404, {});
  };
}

async function loadHook(pluginConfig = {}) {
  const mod = await import(`../index.js?t=${Date.now()}${Math.random()}`);
  let hook;
  mod.default.register({ pluginConfig, on: (name, fn) => { if (name === "before_model_resolve") hook = fn; } });
  assert.ok(hook, "registers before_model_resolve");
  return hook;
}

function writeInstallConfig(cfg) {
  const dir = path.join(tmp, ".openclaw", "config");
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "yieldingbear.json"), JSON.stringify(cfg));
}

describe("before_model_resolve hook", () => {
  before(() => {
    tmp = fs.mkdtempSync(path.join(os.tmpdir(), "yb-plugin-"));
    process.env.HOME = tmp;
    delete process.env.OPENCLAW_HOME;
    delete process.env.YB_API_KEY;
    process.env.YIELDINGBEAR_API_KEY = "grizzly_live_sk_testonly";
    stubFetch();
  });
  after(() => {
    globalThis.fetch = realFetch;
    process.env = realEnv;
    fs.rmSync(tmp, { recursive: true, force: true });
  });

  it("Free plan → lean free model, never Grizzly Auto", async () => {
    plan = "free";
    writeInstallConfig({ routing_mode: "auto", default_model: "yieldingbear/grizzly-max" });
    const out = await (await loadHook())({ prompt: "hello" });
    assert.deepEqual(out, { modelOverride: "nvidia/nemotron-3.5-lightning", providerOverride: "yieldingbear" });
  });

  it("Grizzly Max → Grizzly Auto with the lean model as the 402 fallback", async () => {
    plan = "pro";
    writeInstallConfig({ routing_mode: "auto", default_model: "yieldingbear/grizzly-max" });
    const out = await (await loadHook())({ prompt: "hello" });
    assert.equal(out.modelOverride, "yieldingbear/grizzly-max");
    assert.deepEqual(out.fallbacksOverride, ["yieldingbear/nvidia/nemotron-3.5-lightning"]);
  });

  it("checks the plan with the key in a header, not the URL", async () => {
    const planCall = calls.find((c) => c.url.endsWith("/plan"));
    assert.ok(planCall);
    assert.equal(planCall.url.includes("sk_"), false);
    assert.equal(planCall.headers.Authorization, "Bearer grizzly_live_sk_testonly");
  });

  it("configured high rail → options API with the per-call budget", async () => {
    plan = "pro";
    writeInstallConfig({ routing_mode: "auto" });
    const opsDir = path.join(tmp, ".openclaw", "config", "yieldingbear");
    fs.mkdirSync(opsDir, { recursive: true });
    fs.writeFileSync(path.join(opsDir, "grizzly-ops.json"), JSON.stringify({ skill_rails: { github: "high" } }));
    const out = await (await loadHook({ maxUsdPerCall: 0.05 }))({ prompt: "Skill: github review this PR" });
    assert.equal(out.modelOverride, "anthropic/claude-sonnet-5");
    const opt = calls.filter((c) => c.url.endsWith("/agent/options")).pop();
    assert.equal(opt.method, "POST");
    assert.deepEqual(opt.body.constraints, { min_tier: "high", max_usd: 0.05 });
    assert.equal(opt.body.pricing, "api_key");
    fs.rmSync(path.join(opsDir, "grizzly-ops.json"));
  });

  it("wallet mode: registers the wallet provider, routes Auto to it without a plan check", async () => {
    plan = "free"; // the API key's plan must not matter in wallet mode
    writeInstallConfig({ routing_mode: "auto", default_model: "yieldingbear/grizzly-max" });
    const keyFile = path.join(tmp, "wallet.key");
    fs.writeFileSync(keyFile, "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d", { mode: 0o600 });
    fs.chmodSync(keyFile, 0o600);
    const mod = await import(`../index.js?t=${Date.now()}${Math.random()}`);
    let hook;
    const providers = [];
    mod.default.register({
      pluginConfig: { mode: "wallet", walletKeyFile: keyFile, maxUsdPerCall: 0.05 },
      on: (name, fn) => { if (name === "before_model_resolve") hook = fn; },
      registerProvider: (p) => providers.push(p),
    });
    assert.equal(providers.length, 1);
    const p = providers[0];
    assert.equal(p.id, "yieldingbear-wallet");
    assert.equal(typeof p.prepareRuntimeAuthV2, "function");
    assert.equal(typeof p.prepareRuntimeAuth, "function");
    assert.deepEqual(p.resolveDynamicModel({ modelId: "x/y" }).headers, { "x-yb-max-usd": "0.05" });
    const before = calls.filter((c) => c.url.endsWith("/plan")).length;
    const out = await hook({ prompt: "hello" });
    assert.equal(out.modelOverride, "yieldingbear/grizzly-max");
    assert.equal(out.providerOverride, "yieldingbear-wallet");
    assert.deepEqual(out.fallbacksOverride, ["yieldingbear-wallet/nvidia/nemotron-3.5-lightning"]);
    assert.equal(calls.filter((c) => c.url.endsWith("/plan")).length, before, "no API-key plan check");
    const log = fs.readFileSync(path.join(tmp, ".openclaw", "config", "yieldingbear", "decisions.jsonl"), "utf8");
    assert.ok(!log.includes("59c6995e998f97a5"), "key never logged");
  });

  it("wallet mode without a key: falls back to API-key routing and says why", async () => {
    plan = "pro";
    writeInstallConfig({ routing_mode: "auto" });
    const mod = await import(`../index.js?t=${Date.now()}${Math.random()}`);
    let hook;
    mod.default.register({
      pluginConfig: { mode: "wallet", walletKeyFile: path.join(tmp, "missing.key") },
      on: (name, fn) => { if (name === "before_model_resolve") hook = fn; },
      registerProvider: () => {},
    });
    const out = await hook({ prompt: "hello" });
    assert.equal(out.providerOverride, "yieldingbear");
    assert.equal(out.modelOverride, "yieldingbear/grizzly-max");
    const log = fs.readFileSync(path.join(tmp, ".openclaw", "config", "yieldingbear", "decisions.jsonl"), "utf8");
    assert.match(log, /"kind":"wallet_unavailable".*"fallback":"api_key"/);
  });

  it("catalog and plan unreachable → lean, not Auto", async () => {
    globalThis.fetch = async () => { throw new Error("offline"); };
    writeInstallConfig({ routing_mode: "manual", default_model: "google/gemini-2.5-flash" });
    const out = await (await loadHook())({ prompt: "hello" });
    assert.equal(out.modelOverride, "nvidia/nemotron-3.5-lightning");
    stubFetch();
  });
});
