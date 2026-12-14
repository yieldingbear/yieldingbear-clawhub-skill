// Wallet mode: unit tests on lib/wallet.js with a scripted agent, plus an
// end-to-end run of the real @yieldingbear/agent-sdk against a mocked
// Yielding Bear server (SIWE sign-in, /plan balance, x402 top-up 402 ->
// signed EIP-3009 authorization -> 200). No network, no real funds.
import { after, before, describe, it } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { createWallet, loadWalletKey } from "../lib/wallet.js";

const realEnv = { ...process.env };
let tmp;
before(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), "yb-wallet-"));
  process.env.HOME = tmp;
  delete process.env.YIELDINGBEAR_WALLET_KEY;
});
after(() => {
  process.env = realEnv;
  fs.rmSync(tmp, { recursive: true, force: true });
});

// Throwaway test key (well-known anvil account #1); never holds real funds.
const TEST_KEY = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";

function memStore() {
  let s = null;
  return { load: () => s, save: (v) => (s = { ...v }) };
}

/** Scripted agent: records calls, returns what the test sets. */
function fakeAgent(o = {}) {
  const a = {
    signIns: 0,
    topUps: [],
    balanceReads: 0,
    bal: o.balance ?? 0.1,
    topUpError: o.topUpError || null,
    async signIn() {
      a.signIns += 1;
      return { token: `grizzly_wallet_t${a.signIns}`, expiresAt: new Date(o.expiresAtMs ?? Date.now() + 3600_000).toISOString(), address: "0xabc" };
    },
    async balance() {
      a.balanceReads += 1;
      return a.bal;
    },
    async topUp(usd) {
      if (a.topUpError) throw a.topUpError;
      a.topUps.push(usd);
      a.bal += usd;
      return { paidUsd: usd * 1.0582, creditedUsd: usd, feeUsd: usd * 0.0582, balanceUsd: a.bal, chain: "base", paymentId: `p${a.topUps.length}`, receiptUrl: "https://r" };
    },
    async spend() {
      return {};
    },
  };
  return a;
}

function setup(cfg = {}, agentOpts = {}, extra = {}) {
  const agent = fakeAgent(agentOpts);
  const logs = [];
  let t = extra.startMs ?? Date.parse("2026-12-14T12:00:00Z");
  const w = createWallet(
    { topUpUsd: 1, minBalanceUsd: 0.25, ...cfg },
    {
      log: (r) => logs.push(r),
      now: () => t,
      loadKey: () => ({ key: TEST_KEY }),
      createAgent: async () => agent,
      spendStore: memStore(),
    },
  );
  return { w, agent, logs, advance: (ms) => (t += ms) };
}

describe("wallet mode: runtime auth", () => {
  it("signs in once, returns the session as the API key, tops up when credit is low", async () => {
    const { w, agent, logs } = setup();
    const a = await w.runtimeAuth();
    assert.equal(a.apiKey, "grizzly_wallet_t1");
    assert.equal(a.baseUrl, "https://yieldingbear.com/api/v1");
    assert.deepEqual(agent.topUps, [1]);
    const top = logs.find((l) => l.kind === "wallet_topup");
    assert.equal(top.payment_id, "p1");
    assert.equal(top.chain, "base");
    // Second call: session reused, balance cached and healthy -> no second top-up.
    await w.runtimeAuth();
    assert.equal(agent.signIns, 1);
    assert.deepEqual(agent.topUps, [1]);
  });

  it("does not top up while credit is above minBalanceUsd", async () => {
    const { w, agent } = setup({}, { balance: 2 });
    await w.runtimeAuth();
    assert.deepEqual(agent.topUps, []);
  });

  it("refreshes the session before it expires", async () => {
    const { w, agent, advance } = setup({}, { balance: 5, expiresAtMs: Date.parse("2026-12-14T12:10:00Z") });
    await w.runtimeAuth();
    advance(6 * 60_000); // 4 min left < 5 min refresh window
    const a = await w.runtimeAuth();
    assert.equal(agent.signIns, 2);
    assert.equal(a.apiKey, "grizzly_wallet_t2");
  });

  it("budget exhausted: stops topping up for the day but still returns the session", async () => {
    const err = Object.assign(new Error("Top-up needs $1.06 but the agent budget allows $0.5"), { name: "BudgetExceededError", code: "budget_exceeded" });
    const { w, agent, logs, advance } = setup({}, { balance: 0, topUpError: err });
    const a = await w.runtimeAuth();
    assert.equal(a.apiKey, "grizzly_wallet_t1");
    assert.equal(logs.find((l) => l.kind === "wallet_topup_failed").code, "budget_exceeded");
    agent.topUpError = null;
    advance(61_000);
    await w.runtimeAuth();
    assert.deepEqual(agent.topUps, [], "no top-up later the same UTC day");
    advance(24 * 3600_000);
    await w.runtimeAuth();
    assert.deepEqual(agent.topUps, [1], "next day: allowed again");
  });

  it("settlement pending: never pays again during the hold, re-checks the balance after", async () => {
    const err = Object.assign(new Error("pending"), { code: "x402_settlement_pending" });
    const { w, agent, advance } = setup({}, { balance: 0, topUpError: err });
    await w.runtimeAuth();
    agent.topUpError = null;
    advance(30_000);
    await w.runtimeAuth();
    assert.deepEqual(agent.topUps, [], "held: the first payment may still land");
    agent.bal = 1; // it landed
    advance(2 * 60_000);
    await w.runtimeAuth();
    assert.deepEqual(agent.topUps, [], "balance re-read after the hold; credit arrived, no second payment");
    assert.ok(agent.balanceReads >= 2);
  });

  it("concurrent calls share one sign-in and one top-up", async () => {
    const { w, agent } = setup();
    await Promise.all([w.runtimeAuth(), w.runtimeAuth(), w.runtimeAuth()]);
    assert.equal(agent.signIns, 1);
    assert.deepEqual(agent.topUps, [1]);
  });

  it("a failed balance read does not block the call", async () => {
    const { w, agent, logs } = setup();
    agent.balance = async () => {
      throw Object.assign(new Error("down"), { code: "upstream_error" });
    };
    const a = await w.runtimeAuth();
    assert.equal(a.apiKey, "grizzly_wallet_t1");
    assert.ok(logs.some((l) => l.kind === "wallet_balance_failed"));
    assert.deepEqual(agent.topUps, []);
  });

  it("no key: ready() says why; nothing is signed", async () => {
    const w = createWallet({}, { loadKey: () => ({ error: "no wallet key: set YIELDINGBEAR_WALLET_KEY" }), createAgent: async () => assert.fail("must not create an agent") });
    const r = await w.ready();
    assert.equal(r.ok, false);
    assert.match(r.reason, /no wallet key/);
  });
});

describe("wallet key loading", () => {
  it("accepts a mode-600 key file and refuses one others can read, without echoing the key", () => {
    const f = path.join(tmp, "wallet.key");
    fs.writeFileSync(f, TEST_KEY + "\n", { mode: 0o600 });
    fs.chmodSync(f, 0o600);
    assert.equal(loadWalletKey(f).key, TEST_KEY);
    if (process.platform !== "win32") {
      fs.chmodSync(f, 0o644);
      const r = loadWalletKey(f);
      assert.equal(r.key, undefined);
      assert.match(r.error, /chmod 600/);
      assert.ok(!r.error.includes(TEST_KEY.slice(2, 12)));
    }
  });

  it("validates the env key", () => {
    process.env.YIELDINGBEAR_WALLET_KEY = "0x1234";
    assert.match(loadWalletKey().error, /not a 0x-prefixed/);
    process.env.YIELDINGBEAR_WALLET_KEY = TEST_KEY;
    assert.equal(loadWalletKey().key, TEST_KEY);
    delete process.env.YIELDINGBEAR_WALLET_KEY;
  });
});

describe("wallet mode end to end: real agent SDK against a mocked server", () => {
  it("sign-in, balance, x402 top-up with a valid EIP-3009 signature, session returned", async (t) => {
    let sdk;
    let viem;
    try {
      sdk = await import("@yieldingbear/agent-sdk");
      viem = await import("viem");
    } catch {
      t.skip("@yieldingbear/agent-sdk / viem not installed");
      return;
    }
    const { privateKeyToAccount } = await import("viem/accounts");
    const account = privateKeyToAccount(TEST_KEY);
    const PAY_TO = "0x1111111111111111111111111111111111111111";
    const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913";
    const seen = [];
    let credit = 0.05;
    const enc = (o) => Buffer.from(JSON.stringify(o)).toString("base64");
    const dec = (s) => JSON.parse(Buffer.from(s, "base64").toString());
    const server = async (url, init = {}) => {
      const r = new Request(url, init);
      const p = new URL(url).pathname;
      seen.push({ p, auth: r.headers.get("authorization"), pay: r.headers.get("payment-signature") });
      if (p.endsWith("/auth/wallet/nonce")) return Response.json({ message: `yieldingbear.com wants you to sign in\n${account.address}\nNonce: abc` });
      if (p.endsWith("/auth/wallet/verify")) {
        const { message, signature } = await r.json();
        const ok = await viem.verifyMessage({ address: account.address, message, signature });
        if (!ok) return Response.json({ error: { message: "bad sig" } }, { status: 401 });
        return Response.json({ token: "grizzly_wallet_e2e", expires_at: new Date(Date.now() + 3600_000).toISOString(), address: account.address.toLowerCase() });
      }
      if (p.endsWith("/plan")) {
        if (r.headers.get("authorization") !== "Bearer grizzly_wallet_e2e") return Response.json({}, { status: 401 });
        return Response.json({ tier: "free", balance_usd: credit, wallet_native: true });
      }
      if (p.endsWith("/x402/topup")) {
        const amount = "1058201";
        const header = r.headers.get("payment-signature");
        if (!header) {
          const challenge = {
            x402Version: 2,
            resource: { url },
            accepts: [{ scheme: "exact", network: "eip155:8453", amount, asset: USDC, payTo: PAY_TO, maxTimeoutSeconds: 300, extra: { name: "USD Coin", version: "2" } }],
          };
          return new Response("{}", { status: 402, headers: { "PAYMENT-REQUIRED": enc(challenge), "x-yb-quote-usd": "1.058201" } });
        }
        const pay = dec(header);
        const a = pay.payload.authorization;
        const valid = await viem.verifyTypedData({
          address: account.address,
          domain: { name: "USD Coin", version: "2", chainId: 8453, verifyingContract: USDC },
          types: {
            TransferWithAuthorization: [
              { name: "from", type: "address" },
              { name: "to", type: "address" },
              { name: "value", type: "uint256" },
              { name: "validAfter", type: "uint256" },
              { name: "validBefore", type: "uint256" },
              { name: "nonce", type: "bytes32" },
            ],
          },
          primaryType: "TransferWithAuthorization",
          message: { ...a, value: BigInt(a.value), validAfter: BigInt(a.validAfter), validBefore: BigInt(a.validBefore) },
          signature: pay.payload.signature,
        });
        assert.ok(valid, "EIP-3009 signature verifies");
        assert.equal(a.to.toLowerCase(), PAY_TO);
        assert.equal(a.value, amount);
        credit += 1;
        return Response.json(
          { object: "topup", paid_usd: 1.058201, credited_usd: 1, fee_usd: 0.058201, balance_usd: credit, wallet: account.address.toLowerCase() },
          { headers: { "x-yb-payment-id": "pay_e2e", "x-yb-payment-chain": "base", "x-yb-payment-amount-usd": "1.058201", "x-yb-receipt-url": "https://yieldingbear.com/api/v1/payments/pay_e2e" } },
        );
      }
      return Response.json({ error: { message: "unexpected" } }, { status: 404 });
    };

    process.env.YIELDINGBEAR_WALLET_KEY = TEST_KEY;
    const logs = [];
    const w = createWallet({ topUpUsd: 1, minBalanceUsd: 0.25, maxWalletUsdPerDay: 2 }, { log: (r) => logs.push(r), fetch: server, spendStore: memStore() });
    const a = await w.runtimeAuth();
    delete process.env.YIELDINGBEAR_WALLET_KEY;

    assert.equal(a.apiKey, "grizzly_wallet_e2e");
    const topup = logs.find((l) => l.kind === "wallet_topup");
    assert.equal(topup.payment_id, "pay_e2e");
    assert.equal(topup.balance_usd, 1.05);
    // The top-up was paid with x402 and carried no session token.
    const paid = seen.find((s) => s.p.endsWith("/x402/topup") && s.pay);
    assert.equal(paid.auth, null);
    // The balance read used the session.
    assert.equal(seen.find((s) => s.p.endsWith("/plan")).auth, "Bearer grizzly_wallet_e2e");
    // The day budget counted the top-up.
    assert.equal((await w.spend()).dayUsd, 1.058201);
    // Nothing logged carries the key.
    assert.ok(!JSON.stringify(logs).includes(TEST_KEY.slice(2, 20)));
    void sdk;
  });
});
