# Changelog

## 2.6.0 — 2026-12-11

### Versioning
- Numbered 2.6.0 so it supersedes 2.4.x (published under the `grizzly` slug) and 2.5.0 (branch `grizzly-unify-ops`). There is no 2.3.0.

### Added
- `yb.sh options "<prompt>"`: calls `POST /api/v1/agent/options` (free, no key) and ranks Grizzly Auto, each tier, candidate models and market offers by worst-case cost, tier and tool support. Flags: `--prefer`, `--max-usd`, `--tools`, `--streaming`, `--min-tier`, `--candidates`, `--max-tokens`, `--pricing`, `--json`.
- `yb.sh decide "<prompt>" [--run]`: merges the recommended request patch; `--run` sends it with your API key and `x-yb-max-usd`.
- `yb.sh quote` (x402 price for a call) and `yb.sh x402` (chains, x402 and wallet sign-in status from `/api/v1/chains`).
- `yb.sh set-routing auto|manual [model]`, `yb.sh version`, `models --search`.
- Doctor now checks: key + plan (`GET /api/v1/plan`, no inference), catalog + lean default is live and free, Grizzly tiers, `/api/health/model-routing`, the options API, and x402 availability. Works without a key (skips key checks, exits 0). Reports "x402 not enabled yet, use an API key" when no chain is live.
- Installer: `--yes`, `--skip-runtime`, `--skip-smoke`, `--help`; plan step is skipped when the key already has credits or Grizzly Max; smoke runs before config is written so a 402 on Auto falls back to the lean free model; fetches `yb.sh` into `~/.yieldingbear/bin` when run via `curl | bash`.
- SKILL.md: options/decide flow, budgets, x402 wallet pay-per-call (rates, fee, status), `@yieldingbear/agent-sdk`, OpenClaw plugin install, agent usage guidance.

### Changed
- x402 facts match the live server (2026-12-14): live on Base; paid before the model runs; a failed call keeps the payment as credit with the fee refunded; rates are list price (pinned) or list + 20% of Grizzly's savings (Auto), fee $0.001 or 5.5% per payment and 5% per deposit.
- Auto model is `yieldingbear/grizzly-max` (Grizzly Max). Lean free default comes from the live Grizzly low tier (`nvidia/nemotron-3.5-lightning` today) instead of the retired `liquid/lfm-2.5-2.6b`.
- Plan names and facts match the site: Free (5 RPM), credits (20 RPM), Grizzly Max ($99/mo, 60 RPM). "Grizzly Pro" retired.
- Keys: `grizzly_live_sk_` canonical; `yb_live_sk_` / `yb_test_sk_` still accepted; `YB_API_KEY` alias.
- Copy follows the site voice: One API, efficient per step, no savings percentages.
- Installer `VERSION` 2026.12.11, byte-identical to https://yieldingbear.com/install.sh.

### Fixed
- Keys are no longer passed on the curl command line (read from stdin via `curl -K -`), never printed (status shows the prefix only), and temp files use a private `mktemp -d` directory instead of fixed `/tmp` paths.
- Removed the dashboard default-model sync: that endpoint only accepts a browser session, so it always failed with an API key.
- Hermes/OpenClaw config writes get the key from the environment, not argv.
- Interactive prompts work under `curl | bash` in a terminal and never block without one.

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
