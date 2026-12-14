# Changelog

## Plugin 1.2.0 — 2026-12-14

### Added
- Wallet mode (`mode: "wallet"`): OpenClaw pays Yielding Bear from the agent's own wallet. Registers a `yieldingbear-wallet` provider whose runtime auth is a SIWE wallet session; keeps the wallet's prepaid credit topped up with x402 USDC (`POST /api/v1/x402/topup`) when it falls below `minBalanceUsd`.
- Budgets: `maxWalletUsdPerDay` (persisted across restarts) caps USDC leaving the wallet; `maxUsdPerCall` is sent as `x-yb-max-usd` on every call.
- Safe handling of server answers: a settling top-up is never paid twice (2-minute hold, then a balance re-check); reused payments and budget exhaustion are logged; a failed balance read never blocks a call.
- Wallet key from `YIELDINGBEAR_WALLET_KEY` or a mode-600 key file; group/world-readable files are refused; the key is never logged.
- Falls back to API-key routing (logged as `wallet_unavailable`) without a usable key or on hosts without `registerProvider`.

### Changed
- Grizzly Auto is allowed in wallet mode (wallet credit pays for it); the options API is asked for wallet pricing.

## 2.2.0 — 2026-09-01

### Added
- Full install walkthrough: signup → Pro / credits / free → live model library with $/1M.
- CLI signup offer path: `$10 off Pro × first 3 months` via `https://yieldingbear.com/offer/cli10x3`.
- `yb.sh set-model`, `yb.sh explain`, richer `models` (`--paid` / `--routers`) + routing doctor check.
- Honest routing copy: high/mid/free cascade, live pricing, cache + optional bandit (when enabled).

### Fixed
- Chat Authorization headers use real `$KEY` / `$api_key` (broken `***` placeholder removed).

### Notes
- Referral `$20` first-month stays separate; never stacks with CLI `$10×3`.

## 2.1.0 — 2026-09-01

### Changed
- Marketable, punchy SKILL.md aligned to site voice: **One API. 100+ LLMs. Smart Routing.**
- Frontmatter description drives agent routing + ClawHub search.
- Dual feature tables: Why Yielding Bear + Why this skill.
- CTAs to yieldingbear.com (home, docs, pricing, developers, how-it-works).
- Savings framed as illustrative (not a hard guarantee).
- Free tier: honest $0 upstream only.

### Unchanged
- Install scripts, doctor CLI, correct base URL `https://yieldingbear.com/api/v1`.
- No platform secrets in package or git.

## 2.0.0 — 2026-09-01

### Why skill (not OpenClaw plugin)
- ClawHub publishes **skills**; OpenClaw **plugins** are Node SDK provider extensions.
- Yielding Bear agent setup is install + config + playbook → skill is the correct updatable artifact.

### Added
- Bundled `scripts/install.sh` (Hermes / OpenClaw / shell).
- `scripts/yb.sh` doctor, status, models, smoke.
- Correct base URL everywhere (removed stale `api.yieldingbear.com`).
- Free-model list aligned to OpenRouter `:free` / $0 only.

### Changed
- `openai/gpt-oss-20b` is **paid** (not free).
