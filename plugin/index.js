/**
 * Yielding Bear OpenClaw plugin: before_model_resolve companion.
 *
 * Each turn it picks a Yielding Bear model the account can actually use:
 *   - Grizzly Auto (yieldingbear/grizzly-max) for credits / Grizzly Max accounts
 *   - the installer's pinned model when routing_mode is "manual"
 *   - the lean free model for Free accounts (and as the 402 fallback)
 * Overrides are limited to the Auto id and ids in the live catalog.
 * When an ops config maps a skill to a high/mid rail, POST /api/v1/agent/options
 * chooses the concrete model (with the configured per-call budget as max_usd).
 *
 * mode "wallet" (1.2.0): the agent pays from its own wallet instead of an API
 * key. The plugin registers a "yieldingbear-wallet" provider whose runtime auth
 * is a Sign-In With Ethereum session, and keeps that wallet's prepaid credit
 * topped up with x402 USDC (lib/wallet.js). Without a usable wallet key it
 * falls back to API-key routing.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  AUTO_ROUTER,
  canonicalModelId,
  parseCatalog,
  pickFromOptions,
  selectModelOverride,
  stripEnvelope,
  autoAccess,
  normalizeRail,
} from "./lib/rails.js";
import { createWallet } from "./lib/wallet.js";

const DEFAULT_API = "https://yieldingbear.com/api/v1";
const KEY_RE = /^(grizzly_live_sk_|yb_live_sk_|yb_test_sk_)[A-Za-z0-9_-]+$/;

function home() {
  return process.env.HOME || process.env.USERPROFILE || os.homedir();
}

function firstExisting(paths) {
  for (const p of paths) {
    try {
      if (p && fs.existsSync(p)) return p;
    } catch {
      /* ignore */
    }
  }
  return null;
}

function readJson(p) {
  try {
    if (p && fs.existsSync(p)) return JSON.parse(fs.readFileSync(p, "utf8"));
  } catch {
    /* ignore */
  }
  return null;
}

/** yieldingbear.json written by install.sh (routing_mode, default_model, lean_model, plan_tier, key_file). */
export function installConfigPath(explicit) {
  const h = home();
  const oc = process.env.OPENCLAW_HOME || path.join(h, ".openclaw");
  return firstExisting([
    explicit,
    path.join(oc, "config", "yieldingbear.json"),
    path.join(h, ".yieldingbear", "yieldingbear.json"),
    path.join(h, ".hermes", "config", "yieldingbear.json"),
    path.join(h, ".config", "yieldingbear", "yieldingbear.json"),
  ]);
}

/** grizzly-ops.json (back-compat: routing_mode, default_model, skill_rails, vk_bindings, caps). */
function opsConfigPath(explicit) {
  const h = home();
  const openclaw = path.join(h, ".openclaw", "config", "yieldingbear", "grizzly-ops.json");
  const hermes = path.join(h, ".hermes", "config", "yieldingbear", "grizzly-ops.json");
  return firstExisting([explicit, openclaw, hermes]) || openclaw;
}

/** API key from env or the mode-600 files install.sh writes. Never logged. */
export function loadApiKey(installConfig) {
  const h = home();
  const oc = process.env.OPENCLAW_HOME || path.join(h, ".openclaw");
  const fromEnv = process.env.YIELDINGBEAR_API_KEY || process.env.YB_API_KEY;
  if (fromEnv && KEY_RE.test(fromEnv.trim())) return fromEnv.trim();
  for (const p of [
    installConfig && installConfig.key_file,
    path.join(oc, "secrets", "yieldingbear-token"),
    path.join(h, ".yieldingbear", "secrets", "yieldingbear-token"),
  ]) {
    try {
      if (p && fs.existsSync(p)) {
        const k = fs.readFileSync(p, "utf8").trim();
        if (KEY_RE.test(k)) return k;
      }
    } catch {
      /* ignore */
    }
  }
  return null;
}

function decisionsPath() {
  const base = path.join(home(), ".openclaw", "config", "yieldingbear");
  try {
    fs.mkdirSync(base, { recursive: true });
  } catch {
    /* ignore */
  }
  return path.join(base, "decisions.jsonl");
}

function appendDecision(row) {
  try {
    fs.appendFileSync(decisionsPath(), JSON.stringify(row) + "\n", { mode: 0o600 });
  } catch {
    /* ignore */
  }
}

function sessionSpendUsd(receiptsFile) {
  try {
    if (!fs.existsSync(receiptsFile)) return 0;
    const lines = fs.readFileSync(receiptsFile, "utf8").split("\n").filter(Boolean);
    const cutoff = Date.now() - 4 * 3600 * 1000;
    let sum = 0;
    for (const line of lines) {
      try {
        const r = JSON.parse(line);
        const ts = r.ts ? Date.parse(r.ts) : Date.now();
        if (ts < cutoff) continue;
        if (r.cost_usd != null) sum += Number(r.cost_usd) || 0;
      } catch {
        /* ignore */
      }
    }
    return sum;
  } catch {
    return 0;
  }
}

function capTripped(ops, spend) {
  const cap = ops.daily_usd_cap;
  if (cap != null && cap !== "" && Number.isFinite(Number(cap)) && spend >= Number(cap)) return true;
  return Boolean(ops.burn_down && spend >= Number(ops.burn_down.hard_stop_paid_usd || 15));
}

async function fetchJson(url, { method = "GET", headers = {}, body, timeoutMs = 6000 } = {}) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      method,
      headers: { Accept: "application/json", ...(body ? { "Content-Type": "application/json" } : {}), ...headers },
      body: body ? JSON.stringify(body) : undefined,
      signal: ctrl.signal,
    });
    let json = null;
    try {
      json = await res.json();
    } catch {
      /* non-JSON */
    }
    return { status: res.status, json };
  } catch {
    return { status: 0, json: null };
  } finally {
    clearTimeout(t);
  }
}

/** Small TTL cache; keeps the last good value when a refresh fails. */
function cached(ttlMs, load) {
  let at = 0;
  let value = null;
  return async () => {
    if (value !== null && Date.now() - at < ttlMs) return value;
    const next = await load();
    if (next !== null) {
      value = next;
      at = Date.now();
    }
    return value;
  };
}

export const WALLET_PROVIDER = "yieldingbear-wallet";

export function createRouter(cfg = {}, opts = {}) {
  const apiBase = String(cfg.apiBaseUrl || process.env.YIELDINGBEAR_BASE_URL || DEFAULT_API).replace(/\/+$/, "");
  const keyProvider = cfg.providerOverride || "yieldingbear";
  const wallet = opts.wallet || null; // set in wallet mode
  const walletProvider = cfg.walletProvider || WALLET_PROVIDER;
  let walletFallbackLogged = false;
  const autoModel = canonicalModelId(cfg.defaultModel) || AUTO_ROUTER;
  const ttl = Number(cfg.cacheMs ?? cfg.healthCacheMs ?? 300_000);
  const maxUsd = Number(cfg.maxUsdPerCall) > 0 ? Number(cfg.maxUsdPerCall) : null;
  const useOptions = cfg.useOptionsApi !== false;
  const fallbackToLean = cfg.fallbackToLean !== false;

  const getCatalog = cached(ttl, async () => {
    const r = await fetchJson(`${apiBase}/models`);
    return r.status === 200 && r.json ? parseCatalog(r.json) : null;
  });

  let planKey = null;
  let planAt = 0;
  let planTier = null;
  async function getPlanTier(key) {
    if (!key) return null;
    if (planKey === key && Date.now() - planAt < ttl) return planTier;
    const r = await fetchJson(`${apiBase}/plan`, { headers: { Authorization: `Bearer ${key}` } });
    if (r.status === 200 && r.json && r.json.tier) {
      planKey = key;
      planAt = Date.now();
      planTier = String(r.json.tier);
      return planTier;
    }
    return planKey === key ? planTier : null;
  }

  let walletOn = false;
  async function railPick(prompt, rail, key, autoAllowed, catalog) {
    if (!useOptions || (rail !== "high" && rail !== "mid")) return null;
    const constraints = { min_tier: rail };
    if (maxUsd) constraints.max_usd = maxUsd;
    const r = await fetchJson(`${apiBase}/agent/options`, {
      method: "POST",
      timeoutMs: 5000,
      body: {
        messages: [{ role: "user", content: String(prompt).slice(0, 32_000) }],
        max_tokens: Number(cfg.optionsMaxTokens) > 0 ? Number(cfg.optionsMaxTokens) : 1024,
        prefer: rail === "high" ? "best" : "balanced",
        pricing: key && !walletOn ? "api_key" : "wallet",
        constraints,
      },
    });
    return r.status === 200 ? pickFromOptions(r.json, { autoAllowed, catalog }) : null;
  }

  /** Returns the before_model_resolve result plus the decision for logging. */
  async function resolve(event) {
    const installPath = installConfigPath(cfg.configPath);
    const installConfig = readJson(installPath) || {};
    const opsPath = opsConfigPath(cfg.opsConfigPath);
    const ops = readJson(opsPath) || {};
    const spend = sessionSpendUsd(path.join(path.dirname(opsPath), "receipts.jsonl"));
    const key = loadApiKey(installConfig);
    const prompt = (event && event.prompt) || "";

    // Wallet mode: wallet credit pays, so Auto is allowed and the plan check is skipped.
    walletOn = false;
    if (wallet) {
      const r = await wallet.ready();
      walletOn = r.ok;
      if (!r.ok && !walletFallbackLogged) {
        walletFallbackLogged = true;
        appendDecision({ ts: new Date().toISOString(), kind: "wallet_unavailable", reason: r.reason, fallback: key ? "api_key" : "lean" });
      }
    }
    const provider = walletOn ? walletProvider : keyProvider;

    const [catalog, liveTier] = await Promise.all([getCatalog(), walletOn ? Promise.resolve("wallet") : getPlanTier(key)]);

    // Resolve a user-configured high/mid rail through the options API.
    let pick = null;
    const { skillHint } = stripEnvelope(prompt);
    const railCfg = skillHint && ((ops.vk_bindings || {})[skillHint] || (ops.skill_rails || {})[skillHint]);
    const rail = normalizeRail(railCfg);
    if (rail === "high" || rail === "mid") {
      const routingMode = installConfig.routing_mode || ops.routing_mode || null;
      const { autoAllowed } = autoAccess(liveTier, installConfig.plan_tier || null, routingMode);
      pick = await railPick(prompt, rail, key, autoAllowed, catalog);
    }

    const d = selectModelOverride({
      prompt,
      installConfig,
      opsConfig: ops,
      liveTier,
      catalog,
      forceFree: capTripped(ops, spend),
      railPick: pick,
      leanModel: cfg.leanModel,
    });
    const modelOverride = d.modelOverride === AUTO_ROUTER ? autoModel : d.modelOverride;
    const out = { modelOverride, providerOverride: provider };
    if (fallbackToLean && d.fallbacks.length > 0) {
      out.fallbacksOverride = d.fallbacks.map((m) => `${provider}/${m}`);
    }
    return { out, decision: { ...d, modelOverride, plan: liveTier, session_spend: spend, payer: walletOn ? "wallet" : key ? "api_key" : "none" } };
  }

  return {
    resolve,
    autoModel,
    get provider() {
      return walletOn ? walletProvider : keyProvider;
    },
  };
}

/** OpenAI-compatible provider whose auth is the wallet session (prepareRuntimeAuth). */
export function walletProviderDefinition(cfg, wallet) {
  const apiBase = String(cfg.apiBaseUrl || process.env.YIELDINGBEAR_BASE_URL || DEFAULT_API).replace(/\/+$/, "");
  const id = cfg.walletProvider || WALLET_PROVIDER;
  const maxUsd = Number(cfg.maxUsdPerCall) > 0 ? Number(cfg.maxUsdPerCall) : null;
  const headers = maxUsd ? { "x-yb-max-usd": String(maxUsd) } : undefined;
  const model = (modelId) => ({
    id: modelId,
    name: modelId,
    provider: id,
    api: "openai-completions",
    baseUrl: apiBase,
    reasoning: false,
    input: ["text"],
    // Billed by Yielding Bear from wallet credit; OpenClaw does not meter it.
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 128000,
    maxTokens: 8192,
    ...(headers ? { headers } : {}),
  });
  const auth = async () => wallet.runtimeAuth();
  return {
    id,
    label: "Yielding Bear (wallet)",
    envVars: ["YIELDINGBEAR_WALLET_KEY"],
    auth: [],
    catalog: {
      order: "simple",
      run: async () => {
        const a = await wallet.runtimeAuth();
        return {
          provider: {
            baseUrl: a.baseUrl,
            apiKey: a.apiKey,
            api: "openai-completions",
            ...(headers ? { headers } : {}),
            models: [model(canonicalModelId(cfg.defaultModel) || AUTO_ROUTER)],
          },
        };
      },
    },
    resolveDynamicModel: (ctx) => model(ctx.modelId),
    // Runs before each inference call: fresh session, credit topped up.
    prepareRuntimeAuthV2: auth,
    prepareRuntimeAuth: auth,
  };
}

export default {
  id: "yieldingbear",
  name: "Yielding Bear",
  description:
    "before_model_resolve → Grizzly Auto for credits/Max accounts, the installer's pinned model, or the lean free model (402 fallback).",
  register(api) {
    const cfg = api.pluginConfig || {};
    if (cfg.enabled === false) return;
    let wallet = null;
    if (cfg.mode === "wallet") {
      wallet = createWallet(cfg, {
        log: (row) => appendDecision({ ts: new Date().toISOString(), ...row }),
      });
      if (typeof api.registerProvider === "function") {
        api.registerProvider(walletProviderDefinition(cfg, wallet));
      } else {
        appendDecision({ ts: new Date().toISOString(), kind: "wallet_unavailable", reason: "host has no registerProvider; using API-key routing" });
        wallet = null;
      }
    }
    const router = createRouter(cfg, { wallet });

    api.on("before_model_resolve", async (event) => {
      try {
        const { out, decision } = await router.resolve(event);
        appendDecision({
          ts: new Date().toISOString(),
          skill: decision.skill,
          rail: decision.rail,
          model: decision.modelOverride,
          reason: decision.reason,
          auto_allowed: decision.autoAllowed,
          plan: decision.plan,
          fallbacks: out.fallbacksOverride || [],
          session_spend: decision.session_spend,
          payer: decision.payer,
        });
        return out;
      } catch (err) {
        // Fail closed to the lean free model: never Grizzly Auto on an account we
        // could not check, never a bare frontier id.
        const lean = canonicalModelId(cfg.leanModel) || "nvidia/nemotron-3.5-lightning";
        appendDecision({
          ts: new Date().toISOString(),
          skill: null,
          rail: "free",
          model: lean,
          reason: `hook_error:${String(err && err.message ? err.message : err)}`,
          session_spend: null,
        });
        return { modelOverride: lean, providerOverride: router.provider };
      }
    });
  },
};
