/**
 * Wallet mode: OpenClaw pays Yielding Bear from the agent's own wallet.
 *
 * Before each inference call (prepareRuntimeAuth), the plugin:
 *   1. keeps a Sign-In With Ethereum session (grizzly_wallet_ token) fresh,
 *   2. checks the wallet account's prepaid credit (GET /plan, cached), and
 *   3. tops it up with one x402 USDC payment (POST /x402/topup) when it drops
 *      below minBalanceUsd, within the per-day wallet budget.
 * OpenClaw then sends the call with the session token; the server debits the
 * credit at wallet-agent rates and enforces x-yb-max-usd per call.
 *
 * The private key comes from YIELDINGBEAR_WALLET_KEY or a key file that only
 * its owner can read. It is never logged, written or sent anywhere: it only
 * signs the SIWE message and EIP-3009 USDC authorizations.
 *
 * Server answers it acts on:
 *   503 x402_settlement_pending / x402_credit_pending -> the payment may land:
 *       do not pay again; wait, then re-check the balance.
 *   409 x402_payment_already_used -> logged with its receipt; never re-signed.
 *   budget exhausted -> no more top-ups today; existing credit is still used.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const KEY_RE = /^0x[0-9a-fA-F]{64}$/;
const SESSION_REFRESH_MS = 5 * 60_000;
const PENDING_HOLD_MS = 2 * 60_000;

function home() {
  return process.env.HOME || process.env.USERPROFILE || os.homedir();
}

export function defaultKeyFile() {
  const oc = process.env.OPENCLAW_HOME || path.join(home(), ".openclaw");
  return path.join(oc, "secrets", "yieldingbear-wallet.key");
}

/**
 * Private key from env or a mode-600 file. Returns { key } or { error }.
 * A key file other users can read is refused (and its contents never echoed).
 */
export function loadWalletKey(keyFile) {
  const fromEnv = (process.env.YIELDINGBEAR_WALLET_KEY || "").trim();
  if (fromEnv) return KEY_RE.test(fromEnv) ? { key: fromEnv } : { error: "YIELDINGBEAR_WALLET_KEY is not a 0x-prefixed 32-byte hex key" };
  const p = keyFile || defaultKeyFile();
  let st;
  try {
    st = fs.statSync(p);
  } catch {
    return { error: `no wallet key: set YIELDINGBEAR_WALLET_KEY or create ${p} (chmod 600)` };
  }
  if (process.platform !== "win32" && (st.mode & 0o077) !== 0) {
    return { error: `wallet key file ${p} is readable by other users; run chmod 600 on it` };
  }
  const k = fs.readFileSync(p, "utf8").trim();
  return KEY_RE.test(k) ? { key: k } : { error: `wallet key file ${p} does not hold a 0x-prefixed 32-byte hex key` };
}

/** Day-budget persistence so the cap survives gateway restarts. */
export function fileSpendStore(file) {
  return {
    load() {
      try {
        return JSON.parse(fs.readFileSync(file, "utf8"));
      } catch {
        return null;
      }
    },
    save(state) {
      try {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, JSON.stringify(state), { mode: 0o600 });
      } catch {
        /* ignore */
      }
    },
  };
}

function errCode(err) {
  if (!err) return "error";
  if (err.code) return String(err.code);
  if (err.name === "BudgetExceededError") return "budget_exceeded";
  return "error";
}

/**
 * @param {object} cfg plugin config (apiBaseUrl, walletKeyFile, topUpUsd, minBalanceUsd,
 *   maxWalletUsdPerDay, walletChain, balanceCacheMs, sessionTtlSeconds)
 * @param {object} deps { log(row), now(), createAgent(opts), loadKey(), spendStore, fetch }
 */
export function createWallet(cfg = {}, deps = {}) {
  const apiBase = String(cfg.apiBaseUrl || process.env.YIELDINGBEAR_BASE_URL || "https://yieldingbear.com/api/v1").replace(/\/+$/, "");
  const topUpUsd = Number(cfg.topUpUsd) > 0 ? Number(cfg.topUpUsd) : 1;
  const minBalanceUsd = Number(cfg.minBalanceUsd) >= 0 && cfg.minBalanceUsd !== undefined ? Number(cfg.minBalanceUsd) : 0.25;
  const perDayUsd = Number(cfg.maxWalletUsdPerDay) > 0 ? Number(cfg.maxWalletUsdPerDay) : 5;
  const chain = cfg.walletChain || "base";
  const balanceTtl = Number(cfg.balanceCacheMs) > 0 ? Number(cfg.balanceCacheMs) : 60_000;
  const ttlSeconds = Number(cfg.sessionTtlSeconds) > 0 ? Number(cfg.sessionTtlSeconds) : undefined;
  const now = deps.now || Date.now;
  const log = deps.log || (() => {});
  const loadKey = deps.loadKey || (() => loadWalletKey(cfg.walletKeyFile));
  const spendStore =
    deps.spendStore || fileSpendStore(path.join(home(), ".openclaw", "config", "yieldingbear", "wallet-spend.json"));

  let agentPromise = null;
  let session = null; // { token, expiresAtMs }
  let balance = null; // { usd, at }
  let holdUntil = 0; // after a pending payment: no new top-up until then
  let budgetDay = null; // UTC day the budget ran out
  let inflight = null;
  let disabledReason = null;

  async function defaultCreateAgent(opts) {
    const [{ GrizzlyAgent }, { privateKeyToAccount }] = await Promise.all([
      import("@yieldingbear/agent-sdk"),
      import("viem/accounts"),
    ]);
    const { privateKey, ...rest } = opts;
    return new GrizzlyAgent({ ...rest, signer: privateKeyToAccount(privateKey) });
  }

  function getAgent() {
    if (!agentPromise) {
      agentPromise = (async () => {
        const k = loadKey();
        if (!k || !k.key) {
          disabledReason = (k && k.error) || "no wallet key";
          throw Object.assign(new Error(disabledReason), { code: "wallet_key_missing" });
        }
        const create = deps.createAgent || defaultCreateAgent;
        return create({
          baseUrl: apiBase,
          privateKey: k.key,
          // auto: x402 before sign-in, the session's credit after it; topUp() always pays with x402.
          payment: "auto",
          chains: [chain],
          strictChains: true,
          budget: { perDayUsd },
          spendStore,
          ...(deps.fetch ? { fetch: deps.fetch } : {}),
        });
      })();
      agentPromise.catch(() => {
        agentPromise = null;
      });
    }
    return agentPromise;
  }

  async function ensureSession(agent) {
    if (session && session.expiresAtMs - now() > SESSION_REFRESH_MS) return session;
    const s = await agent.signIn({ chain, ...(ttlSeconds ? { ttlSeconds } : {}) });
    session = { token: s.token, expiresAtMs: Date.parse(s.expiresAt) || now() + 3600_000, address: s.address };
    balance = null;
    log({ kind: "wallet_session", address: s.address, expires_at: s.expiresAt });
    return session;
  }

  async function readBalance(agent) {
    if (balance && now() - balance.at < balanceTtl) return balance.usd;
    const usd = await agent.balance();
    balance = { usd, at: now() };
    return usd;
  }

  async function maybeTopUp(agent) {
    const today = new Date(now()).toISOString().slice(0, 10);
    if (budgetDay === today || now() < holdUntil) return;
    const usd = await readBalance(agent);
    if (usd >= minBalanceUsd) return;
    try {
      const t = await agent.topUp(topUpUsd);
      balance = { usd: t.balanceUsd, at: now() };
      log({
        kind: "wallet_topup",
        usd: t.paidUsd,
        credited_usd: t.creditedUsd,
        fee_usd: t.feeUsd,
        balance_usd: t.balanceUsd,
        chain: t.chain,
        payment_id: t.paymentId,
        receipt_url: t.receiptUrl,
      });
    } catch (err) {
      const code = errCode(err);
      if (code === "budget_exceeded") {
        budgetDay = today;
      } else if (code === "x402_settlement_pending" || code === "x402_credit_pending") {
        // The USDC may have moved: never pay again for it. Re-check later.
        holdUntil = now() + PENDING_HOLD_MS;
        balance = null;
      }
      log({ kind: "wallet_topup_failed", code, balance_usd: usd, message: String((err && err.message) || err).slice(0, 200) });
    }
  }

  /** prepareRuntimeAuth result: the wallet session as the provider's API key. */
  async function runtimeAuth() {
    if (inflight) return inflight;
    inflight = (async () => {
      const agent = await getAgent();
      const s = await ensureSession(agent);
      try {
        await maybeTopUp(agent);
      } catch (err) {
        // A failed balance read must not block a call the credit may cover.
        log({ kind: "wallet_balance_failed", code: errCode(err) });
      }
      return { apiKey: s.token, baseUrl: apiBase, expiresAt: s.expiresAtMs };
    })();
    try {
      return await inflight;
    } finally {
      inflight = null;
    }
  }

  /** The server debited a call: refresh the balance soon. */
  function invalidateBalance() {
    balance = null;
  }

  /** Can wallet mode run? Loads the key once; never throws. */
  async function ready() {
    try {
      await getAgent();
      return { ok: true };
    } catch (err) {
      return { ok: false, reason: disabledReason || String((err && err.message) || err) };
    }
  }

  return {
    ready,
    runtimeAuth,
    invalidateBalance,
    get disabledReason() {
      return disabledReason;
    },
    async spend() {
      const a = await getAgent();
      return a.spend();
    },
  };
}
