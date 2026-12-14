# Yielding Bear: OpenClaw Plugin

Routes every OpenClaw turn through Yielding Bear with `before_model_resolve`. One API for 100+ models; the plugin picks a model your account can actually use:

| Account | Model each turn | If the call fails (e.g. 402) |
|--|--|--|
| Credits, Grizzly Max, Team | Grizzly Auto `yieldingbear/grizzly-max` (Grizzly fits lean, mid or frontier per request) | lean free model |
| Installer chose **manual** | your pinned model, if it is still in the live catalog | lean free model |
| Free | lean free model `nvidia/nemotron-3.5-lightning` (or the next live free model) | n/a |

## Install

```bash
# 1. Key + provider config (writes ~/.openclaw/config/yieldingbear.json and the yieldingbear provider)
curl -fsSL https://yieldingbear.com/install.sh | bash

# 2. Plugin
openclaw plugins install clawhub:@yieldingbear/yieldingbear --accept-capabilities
openclaw plugins enable yieldingbear
openclaw gateway restart
```

The plugin reads conversation prompts, so allow it in `openclaw.json`:

```json
{
  "plugins": {
    "entries": {
      "yieldingbear": {
        "enabled": true,
        "hooks": { "allowConversationAccess": true },
        "config": { "maxUsdPerCall": 0.05 }
      }
    }
  }
}
```

Local dev: `openclaw plugins install --link ./plugin --force && openclaw plugins enable yieldingbear`.

## Wallet Mode (1.2.0): The Agent Pays From Its Own Wallet

Instead of an API key, the agent can pay Yielding Bear with USDC from its own wallet on Base. Set `mode: "wallet"`:

```json
{
  "plugins": {
    "entries": {
      "yieldingbear": {
        "enabled": true,
        "hooks": { "allowConversationAccess": true },
        "config": { "mode": "wallet", "maxUsdPerCall": 0.05, "topUpUsd": 1, "maxWalletUsdPerDay": 5 }
      }
    }
  }
}
```

Give it a dedicated wallet holding only what the agent may spend, as a key file only you can read:

```bash
mkdir -p ~/.openclaw/secrets && umask 077
printf '%s\n' "$AGENT_WALLET_KEY" > ~/.openclaw/secrets/yieldingbear-wallet.key   # 0x + 64 hex
chmod 600 ~/.openclaw/secrets/yieldingbear-wallet.key
```

(or set `YIELDINGBEAR_WALLET_KEY`). The plugin refuses a key file other users can read and never logs or sends the key; it only signs the sign-in message and USDC authorizations.

How it works:

1. The plugin registers a `yieldingbear-wallet` provider and routes turns to it. Grizzly Auto is allowed, since wallet credit pays for it.
2. Before each call (`prepareRuntimeAuth`) it keeps a Sign-In With Ethereum session fresh and uses it as the API key. The call is billed from the wallet's prepaid credit at wallet-agent rates: list price for a pinned model, or list plus 20% of Grizzly's savings for Auto.
3. When credit drops below `minBalanceUsd`, it adds `topUpUsd` with one x402 payment (`POST /api/v1/x402/topup`, fee $0.001 or 5.5%, whichever is larger). The payment settles before the credit is used. Its receipt is logged to `decisions.jsonl`.
4. `maxWalletUsdPerDay` caps what leaves the wallet per UTC day (kept across restarts). `maxUsdPerCall` is sent as `x-yb-max-usd` on every call, so the server enforces it.
5. If a top-up is still settling (503 `x402_settlement_pending`) the plugin never pays again for it: it waits two minutes and re-checks the balance. A reused payment (409) is logged with its receipt.
6. With no usable key, or on an OpenClaw host without provider registration, it falls back to API-key routing and logs why (`wallet_unavailable`).

Needs `@yieldingbear/agent-sdk` 0.2+ and `viem` (installed as optional dependencies), and an OpenClaw host with `api.registerProvider` and `prepareRuntimeAuthV2` (or the older `prepareRuntimeAuth`).

## How It Decides

1. **Plan**: `GET /api/v1/plan` with your key (cached 5 min). Grizzly Auto is used only on credits, Grizzly Max, Team or Enterprise. If the plan can't be checked, the installer's `plan_tier`, then its routing choice decide; with neither, the lean model is used.
2. **Routing choice**: `routing_mode` / `default_model` from the installer's `yieldingbear.json`; `grizzly-ops.json` is still read for older setups. Switch with `yb.sh set-routing auto|manual [model]`.
3. **Live catalog**: overrides are limited to Grizzly Auto and ids listed by `GET /api/v1/models` (cached 5 min). A pin that left the catalog is dropped.
4. **Rails you configure**: map a skill to `high` / `mid` / `free` in `grizzly-ops.json` (`skill_rails` or `vk_bindings`). For `high` / `mid` the plugin asks `POST /api/v1/agent/options` (free, no upstream call) for the best eligible model under your `maxUsdPerCall`, and uses it only if it is in the catalog. There is no built-in skill map: by default Grizzly Auto picks.
5. **Fallback**: non-lean picks return `fallbacksOverride: ["yieldingbear/<lean model>"]`, so a 402 or failure retries on the free model. Needs an OpenClaw release with `fallbacksOverride` (October 2026+); older hosts ignore it. OpenClaw may pause a credential for a few minutes after a billing error, so the plan check above is the main guard.
6. **Errors**: if the hook itself fails it returns the lean free model, never Grizzly Auto and never a bare `claude-*` / `gpt-*` id.

Decisions are logged (no keys, no prompts) to `~/.openclaw/config/yieldingbear/decisions.jsonl`.

### Per-Call Budget

A model-resolve hook can't add request headers, so `maxUsdPerCall` caps the options-API choice. To enforce the same ceiling on every request server-side, add the header to the provider:

```json
{ "models": { "providers": { "yieldingbear": { "headers": { "x-yb-max-usd": "0.05" } } } } }
```

Grizzly steps down a tier to fit instead of overspending.

## Config

| Key | Default | |
|--|--|--|
| `defaultModel` | `yieldingbear/grizzly-max` | Auto id (legacy `yieldingbear/grizzly-1.0g-pro` maps here) |
| `leanModel` | installer `lean_model`, else `nvidia/nemotron-3.5-lightning` | free model + fallback |
| `configPath` | `~/.openclaw/config/yieldingbear.json` | installer config |
| `maxUsdPerCall` | none | budget for options-API picks |
| `useOptionsApi` / `fallbackToLean` | `true` / `true` | |
| `apiBaseUrl` | `https://yieldingbear.com/api/v1` | |
| `cacheMs` | `300000` | plan + catalog cache |
| `mode` | `api_key` | `wallet` pays from the agent's wallet (above) |
| `walletKeyFile` | `~/.openclaw/secrets/yieldingbear-wallet.key` | or `YIELDINGBEAR_WALLET_KEY` |
| `topUpUsd` / `minBalanceUsd` | `1` / `0.25` | top-up size and trigger |
| `maxWalletUsdPerDay` | `5` | USDC the wallet may pay per UTC day |
| `walletChain` | `base` | |

`healthUrl` is accepted but ignored since 1.1.0.

## Wallet Pay-Per-Call (x402)

x402 USDC pay-per-call is live on Base (`GET https://yieldingbear.com/api/v1/chains` lists the live chains). It is paid before the model runs; if a call fails, the payment stays as credit on the paying wallet and the fee is refunded. In API-key mode the plugin routes key traffic; in wallet mode (above) the agent pays from its own wallet. Agents that hold their own wallet pay over plain HTTP (call with no key, answer the 402) or with `@yieldingbear/agent-sdk` (x402 auto-pay, SIWE sessions, budgets, options/decide), which is not on npm yet.

## Product

- API: `https://yieldingbear.com/api/v1` · Agent manifest: `https://yieldingbear.com/api/v1/agent`
- Keys: `YIELDINGBEAR_API_KEY` (`grizzly_live_sk_…`; legacy `yb_live_sk_…`) from https://yieldingbear.com/dashboard?tab=developer
- Plans: Free (free models, 5 RPM) · credits (20 RPM) · Grizzly Max ($99/mo, 60 RPM)

## Tests

```bash
npm test
```

No network needed: the hook test stubs `fetch` and uses a temp `HOME`.
