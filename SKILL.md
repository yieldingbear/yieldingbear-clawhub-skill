---
name: yieldingbear
description: "Yielding Bear for Hermes and OpenClaw agents: One API for 100+ models, Grizzly Auto routing, an options/decide API that ranks models for each step by worst-case cost, tier and tool support, per-call budgets, and x402 USDC pay-per-call from a wallet. Installer, doctor and CLI. https://yieldingbear.com"
homepage: https://yieldingbear.com
metadata:
  author: Yielding Bear LLC
  version: "2.6.0"
  openclaw:
    requires:
      bins: ["curl", "bash"]
    primaryEnv: YIELDINGBEAR_API_KEY
    emoji: "🐻"
---

# Yielding Bear

**The Inference Layer For Autonomous Agents.**
One API for 100+ models, plus an agent SDK. Agents pick the most efficient model for every step, cap what each call can cost, and can pay per call from their own wallet.

→ **https://yieldingbear.com**

## What You Get

| | |
|--|--|
| **One API** | Every model behind one base URL. Any OpenAI SDK works: swap one line, keep your code. |
| **Grizzly Auto** | `yieldingbear/grizzly-max` fits a lean, mid or frontier model to each request with live prices. |
| **Decide** | The options API ranks Grizzly's pick, each tier and your candidate models for the exact prompt, before a cent is spent. Free, no key. |
| **Budgets** | A per-call ceiling the agent sets. Grizzly steps down a tier to fit instead of overspending. |
| **Pay** | API key (Free, credits or Grizzly Max), or x402 USDC per call from a wallet. Paid before the model runs; if a call fails, the payment stays as credit and the fee is refunded. |
| **Prove** | Every wallet payment has a receipt: model, tokens, cost, and the onchain transaction (EIP-712 signed when the server has a signing key). |

## Install

```bash
# One line (same installer as this skill)
curl -fsSL https://yieldingbear.com/install.sh | bash

# From ClawHub
clawhub install yieldingbear
bash ~/.openclaw/skills/yieldingbear/scripts/install.sh

# Non-interactive (CI, agents)
YIELDINGBEAR_API_KEY=grizzly_live_sk_… bash scripts/install.sh --yes
```

OpenClaw users can also add the plugin, which routes every turn through Yielding Bear:

```bash
openclaw plugins install clawhub:@yieldingbear/yieldingbear --accept-capabilities
openclaw plugins enable yieldingbear && openclaw gateway restart
```

The installer:

1. **Account**: opens signup with the CLI offer, then the developer dashboard for a key.
2. **API Key**: `grizzly_live_sk_…` (legacy `yb_live_sk_…` still works), checked against your plan, stored mode 600.
3. **Plan**: Free, credits or Grizzly Max. Skipped when the key already has credits or Max.
4. **Routing**: Grizzly Auto, or a pinned model. Free plans pin the live lean free model.
5. **Runtime**: adds a `yieldingbear` provider to Hermes `config.yaml` or OpenClaw `openclaw.json` (backups kept), runs a smoke call and `yb.sh doctor`.

Env knobs: `YIELDINGBEAR_PLAN=free|credits|max`, `YIELDINGBEAR_ROUTING_MODE=auto|manual`, `YIELDINGBEAR_DEFAULT_MODEL=<id>`, `YIELDINGBEAR_SET_DEFAULT=1` (make it the OpenClaw primary). Flags: `--yes`, `--skip-runtime`, `--skip-smoke`, `--help`.

## How Agents Should Use This Skill

- **Routine step** (summarize, classify, format): pin the lean free model or let Grizzly Auto pick.
- **Unsure which model fits**: run `yb.sh options "<prompt>"` first and buy the recommended option's request patch.
- **Hard step** (multi-file code, planning, tool loops): `--min-tier mid` or `high`, and `--tools` when it calls tools.
- **Spend limit**: pass `--max-usd` (or header `x-yb-max-usd`) so the call cannot exceed it.
- **No key, own wallet**: use x402 when `yb.sh x402` shows it enabled; otherwise ask the operator for an API key.

## Wire Once

| | |
|--|--|
| Base URL | `https://yieldingbear.com/api/v1` |
| Key | `grizzly_live_sk_…` from the [developer dashboard](https://yieldingbear.com/dashboard?tab=developer) |
| Auto | `yieldingbear/grizzly-max` (Grizzly Max or credits) |
| Lean free pin | `nvidia/nemotron-3.5-lightning` (live list: `yb.sh models --free`) |
| Agent manifest | `GET https://yieldingbear.com/api/v1/agent` |

```python
import os
from openai import OpenAI

client = OpenAI(api_key=os.environ["YIELDINGBEAR_API_KEY"], base_url="https://yieldingbear.com/api/v1")
client.chat.completions.create(
    model="yieldingbear/grizzly-max",          # or a pinned catalog id
    messages=[{"role": "user", "content": "hi"}],
    extra_headers={"x-yb-max-usd": "0.01"},    # optional per-call ceiling
)
```

## Grizzly Auto vs Pinned Models

| | Grizzly Auto | Pinned |
|--|--|--|
| Model id | `yieldingbear/grizzly-max` | any id from `yb.sh models` |
| Who picks | Grizzly, per request: lean, mid or frontier | you |
| Plans | Grizzly Max or credits | Free: free models only. Credits or Max: full catalog |
| Steer it | `routing.tier: low\|mid\|high`, `routing.force: <id>` in the body (or `x-yb-routing-tier`, `x-yb-routing-force`) | n/a |

Switch any time: `yb.sh set-routing auto` or `yb.sh set-routing manual [model]`.

## Agentic Inference: Options and Decide

Ask before you spend. `POST /api/v1/agent/options` takes a normal chat body plus `constraints` and `prefer`, and returns every option with its worst-case cost, tier, tool support and the exact request patch to buy it. Free, no key, no upstream call.

```bash
yb.sh options "Refactor auth.ts and add tests" --tools --min-tier mid --max-usd 0.05
yb.sh decide  "Summarize this thread" --prefer balanced          # prints the merged request
yb.sh decide  "Summarize this thread" --max-usd 0.01 --run        # sends it with your key
```

```bash
curl -s https://yieldingbear.com/api/v1/agent/options -H 'Content-Type: application/json' -d '{
  "messages": [{"role": "user", "content": "Refactor auth.ts and add tests"}],
  "max_tokens": 1500,
  "constraints": {"max_usd": 0.05, "require_tools": true, "min_tier": "mid", "candidates": ["google/gemini-2.5-flash"]},
  "prefer": "balanced",
  "pricing": "api_key"
}'
# → { recommended, recommendation_reason, request_profile.classifier,
#     options: [{ id, tier, routed_model, expected_max_usd, x402_ceiling_usd,
#                 supports_tools, eligible, excluded_because, request_patch, sourced_from }] }
```

`prefer` is `balanced` (Grizzly's pick when it fits), `best` (highest tier that fits) or `cheapest` (lowest worst-case cost). `pricing` is `wallet` (x402 and wallet-session rates, the default) or `api_key` (catalog rates). `yb.sh` picks `api_key` when a key is configured.

## Wallet Pay-Per-Call (x402)

Agents with a wallet can pay per call in USDC with no account: call `/chat/completions` with no key, answer the 402 by signing the quoted EIP-3009 authorization, get the answer. Live on Base today (`x-yb-chain` picks a chain once more are on), plus Sign-In With Ethereum sessions to spend a prepaid balance.

- **Status**: live on Base. `yb.sh x402` (or `GET /api/v1/chains`) shows which chains are live. If it reports **x402 not enabled yet**, use an API key.
- **Rates**: OpenRouter list price for a model you pin. Grizzly Auto: the served model at list plus 20% of what it saved versus Claude Sonnet 4.6 at list (only when the savings exceed the fee, never more than Sonnet would have cost). Fees: $0.001 or 5.5% of each x402 payment, whichever is larger; 5% on deposits. Never above catalog. API keys pay catalog rates.
- **Safety**: the quote is a ceiling and settles before the model runs; the unused part stays as wallet credit. If a call fails, the whole payment stays as credit and the fee is refunded. Reusing a payment returns 409 with its receipt; a 503 `x402_settlement_pending` means do not pay again.
- **Price a call**: `yb.sh quote "<prompt>" --model <id>` (free, no key).
- **SDK**: `@yieldingbear/agent-sdk` (not on npm yet; use the HTTP API meanwhile) wraps x402 auto-pay, SIWE sessions, per-call/day budgets, options + decide, chain preference and an OpenAI SDK adapter.

```ts
import { GrizzlyAgent } from '@yieldingbear/agent-sdk';
const agent = new GrizzlyAgent({ signer, chains: ['base'], budget: { perCallUsd: 0.05, perDayUsd: 5 } });
const r = await agent.chat({ messages, max_tokens: 800 }, { decide: { prefer: 'balanced' } });
```

## Plans

| Plan | Price | What |
|--|--|--|
| **Free** | $0 | Free models, 5 RPM, up to 5 keys |
| **Credits** | from $10, never expire | Full catalog + Grizzly Auto, 20 RPM |
| **Grizzly Max** | $99/mo | Grizzly Auto, $30/mo included premium allowance, 60 RPM, up to 100 keys |

CLI and ClawHub installs: **$10 off Grizzly Max for the first 3 months** ($89, then $99) via `https://yieldingbear.com/offer/cli10x3`. Referral links get $20 off the first month instead. Offers never stack.

## CLI Reference

```bash
Y=~/.openclaw/skills/yieldingbear/scripts/yb.sh   # or ~/.yieldingbear/bin/yb.sh
bash $Y doctor                  # key + plan, catalog, routing health, options API, x402 status
bash $Y status                  # paths, key prefix only, routing, model
bash $Y models --free           # live catalog (--paid, --search sonnet)
bash $Y set-routing auto        # Grizzly Auto
bash $Y set-model <id>          # pin one model
bash $Y options "<prompt>"      # rank options for one step
bash $Y decide "<prompt>" --run # buy the recommended option with your key
bash $Y quote "<prompt>"        # x402 price for a call
bash $Y x402                    # chains, x402 and wallet sign-in status
bash $Y explain                 # routing, budgets and payment in one page
bash $Y smoke [model]           # one tiny chat call
```

`doctor` works without a key (it skips key checks and says so) and reports x402 as not enabled until a chain is live.

## Links

- Site: https://yieldingbear.com
- For agents: https://yieldingbear.com/for-agents
- Docs: https://yieldingbear.com/docs · Onchain: https://yieldingbear.com/docs/onchain
- Pricing: https://yieldingbear.com/pricing
- Keys: https://yieldingbear.com/dashboard?tab=developer
- Agent manifest: https://yieldingbear.com/api/v1/agent · https://yieldingbear.com/llms.txt
- OpenClaw plugin: https://clawhub.ai/yieldingbear/plugins/yieldingbear
- Source: https://github.com/yieldingbear/yieldingbear-clawhub-skill

## Security

- Never commit real `grizzly_live_sk_*` / `yb_live_sk_*` keys, wallet private keys, or ClawHub tokens.
- Keys live only in `~/.hermes|.openclaw|.config/yieldingbear/secrets/` and `~/.yieldingbear/secrets/` (mode 600). Hermes and OpenClaw configs get the key only when you run the installer there.
- The scripts never print keys and pass them to curl on stdin, not the command line.
- Free means true $0 upstream models. Paid models need credits or Grizzly Max.

## Update

```bash
clawhub update yieldingbear
```
