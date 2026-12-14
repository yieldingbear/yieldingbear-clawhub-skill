#!/usr/bin/env bash
# Yielding Bear agent installer (2026.12.11)
#
# Usage:
#   curl -fsSL https://yieldingbear.com/install.sh | bash
#   YIELDINGBEAR_API_KEY=grizzly_live_sk_... bash install.sh --yes
#   bash install.sh --help
# OpenClaw plugin (per-turn routing hook):
#   openclaw plugins install clawhub:@yieldingbear/yieldingbear --accept-capabilities && openclaw plugins enable yieldingbear && openclaw gateway restart
#
# Flow:
#   0) Account: sign up (CLI offer cli10x3) and create an API key
#   1) API key: grizzly_live_sk_ (legacy yb_live_sk_ / yb_test_sk_), checked with GET /api/v1/plan
#   2) Plan: Free | credits | Grizzly Max (skipped when the key already has credits or Max)
#   3) Routing: Grizzly Auto (yieldingbear/grizzly-max) or a pinned model; wires Hermes / OpenClaw
#   4) Smoke + yb.sh doctor (catalog, routing health, agent options, x402 status)
#
# Wallet agents need no key: they pay per call with x402 USDC (when enabled) through
# @yieldingbear/agent-sdk. Run `yb.sh x402` to see which chains are live.
#
# Non-interactive: set YIELDINGBEAR_API_KEY (or YB_API_KEY) and pass --yes.
# No terminal and no key: prints next steps and exits 2. Keys are stored mode 600
# and never printed or passed on a command line.

set -euo pipefail

VERSION="2026.12.11"
SITE_URL="${YIELDINGBEAR_SITE_URL:-https://yieldingbear.com}"
BASE_URL="${YIELDINGBEAR_BASE_URL:-${SITE_URL}/api/v1}"
DASHBOARD_URL="${SITE_URL}/dashboard?tab=developer"
PRICING_URL="${SITE_URL}/pricing"
CREDITS_URL="${SITE_URL}/dashboard?tab=overview"
# /signup?offer=cli10x3&yb_source=cli&next=/dashboard?tab=developer
OFFER_NEXT_ENC="%2Fsignup%3Foffer%3Dcli10x3%26yb_source%3Dcli%26next%3D%2Fdashboard%3Ftab%3Ddeveloper"
OFFER_URL="${SITE_URL}/offer/cli10x3?next=${OFFER_NEXT_ENC}"
MAX_OFFER_URL="${SITE_URL}/offer/cli10x3?next=/pricing"
AUTO_MODEL="yieldingbear/grizzly-max"
LEAN_FALLBACK="nvidia/nemotron-3.5-lightning"
PLUGIN_INSTALL="openclaw plugins install clawhub:@yieldingbear/yieldingbear --accept-capabilities"
PLUGIN_ENABLE="openclaw plugins enable yieldingbear && openclaw gateway restart"
YB_SH_URL="${YIELDINGBEAR_YB_SH_URL:-https://raw.githubusercontent.com/yieldingbear/yieldingbear-clawhub-skill/main/scripts/yb.sh}"

usage() {
  cat <<EOF
Yielding Bear installer v${VERSION}

  curl -fsSL ${SITE_URL}/install.sh | bash
  YIELDINGBEAR_API_KEY=grizzly_live_sk_... bash install.sh --yes

Flags
  -y, --yes          Non-interactive (no prompts, no browser)
  --skip-runtime     Do not edit Hermes / OpenClaw config files
  --skip-smoke       Skip the test chat call
  -h, --help         This help
  --version          Print the installer version

Environment
  YIELDINGBEAR_API_KEY        API key (legacy alias YB_API_KEY)
  YIELDINGBEAR_PLAN           free | credits | max | skip   (plan step answer)
  YIELDINGBEAR_ROUTING_MODE   auto | manual
  YIELDINGBEAR_DEFAULT_MODEL  model to pin (manual) or use
  YIELDINGBEAR_SET_DEFAULT=1  also make Yielding Bear the OpenClaw primary model

No key? Wallet agents can pay per call with x402 via @yieldingbear/agent-sdk.
Check availability: bash yb.sh x402  (or GET ${BASE_URL}/chains)
EOF
}

ASSUME_YES=0
SKIP_RUNTIME="${YIELDINGBEAR_SKIP_RUNTIME:-0}"
SKIP_SMOKE="${YIELDINGBEAR_SKIP_SMOKE:-0}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes|--non-interactive) ASSUME_YES=1 ;;
    --skip-runtime) SKIP_RUNTIME=1 ;;
    --skip-smoke) SKIP_SMOKE=1 ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "$VERSION"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; GREEN=$'\033[32m'
  YELLOW=$'\033[33m'; RED=$'\033[31m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
else
  BOLD=""; DIM=""; GREEN=""; YELLOW=""; RED=""; CYAN=""; RESET=""
fi
say()  { printf '%b\n' "$*"; }
ok()   { say "${GREEN}OK${RESET}  $*"; }
warn() { say "${YELLOW}!${RESET}   $*"; }
die()  { say "${RED}ERR${RESET} $*" >&2; exit 1; }
hr()   { say "${DIM}----------------------------------------------${RESET}"; }
have_py() { command -v python3 >/dev/null 2>&1; }

# Interactive only with a controlling terminal. curl | bash in a terminal still
# prompts (reads /dev/tty); CI, agents and --yes never block on a prompt.
HAS_TTY=0
if [[ "$ASSUME_YES" -eq 0 ]] && { : < /dev/tty; } 2>/dev/null && [[ -t 1 || -t 2 ]]; then
  HAS_TTY=1
fi

read_tty() {
  # read_tty <var> [-s]
  local __var="$1" __secret="${2:-}" __val=""
  if [[ "$HAS_TTY" -eq 1 ]]; then
    if [[ "$__secret" == "-s" ]]; then IFS= read -r -s __val < /dev/tty || true
    else IFS= read -r __val < /dev/tty || true
    fi
  fi
  printf -v "$__var" '%s' "$__val"
}

open_url() {
  [[ "$HAS_TTY" -eq 1 ]] || return 1
  if command -v open >/dev/null 2>&1; then open "$1" >/dev/null 2>&1 && return 0
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$1" >/dev/null 2>&1 && return 0
  fi
  return 1
}

valid_model_id() { [[ "$1" =~ ^[A-Za-z0-9._:/-]{3,200}$ ]]; }

valid_key() {
  [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  case "$1" in
    grizzly_live_sk_*|yb_live_sk_*|yb_test_sk_*) return 0 ;;
    *) return 1 ;;
  esac
}

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/yb-install.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT

http_get() {
  # http_get <url> <outfile> [timeout] → status code (000 on network error)
  local code
  code="$(curl -sS -m "${3:-20}" -o "$2" -w '%{http_code}' -H 'Accept: application/json' "$1" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

auth_request() {
  # auth_request <GET|POST> <url> <outfile> <timeout> [json body]
  # The key goes to curl on stdin (-K -), never on the command line.
  local code
  if [[ -n "${5:-}" ]]; then
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$api_key" | curl -K - -sS -m "$4" \
      -o "$3" -w '%{http_code}' -X "$1" -H 'Content-Type: application/json' \
      -H 'Accept: application/json' --data-binary "$5" "$2" 2>/dev/null || true)"
  else
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$api_key" | curl -K - -sS -m "$4" \
      -o "$3" -w '%{http_code}' -X "$1" -H 'Accept: application/json' "$2" 2>/dev/null || true)"
  fi
  printf '%s' "${code:-000}"
}

command -v curl >/dev/null 2>&1 || die "curl is required"

if [[ -z "${YIELDINGBEAR_API_KEY:-}" && -n "${YB_API_KEY:-}" ]]; then
  YIELDINGBEAR_API_KEY="$YB_API_KEY"
fi

# ── Runtime paths ──────────────────────────────────────────────────────────
AGENT="shell"
if [[ -n "${HERMES_HOME:-}" || -d "${HOME}/.hermes" ]]; then
  AGENT="hermes"; ROOT="${HERMES_HOME:-$HOME/.hermes}"
  SECRETS_DIR="$ROOT/secrets"; CONFIG_DIR="$ROOT/config"
elif [[ -n "${OPENCLAW_HOME:-}" || -d "${HOME}/.openclaw" ]]; then
  AGENT="openclaw"; ROOT="${OPENCLAW_HOME:-$HOME/.openclaw}"
  SECRETS_DIR="$ROOT/secrets"; CONFIG_DIR="$ROOT/config"
else
  SECRETS_DIR="$HOME/.config/yieldingbear/secrets"; CONFIG_DIR="$HOME/.config/yieldingbear"
fi
KEY_FILE="$SECRETS_DIR/yieldingbear-token"
CONFIG_FILE="$CONFIG_DIR/yieldingbear.json"
ENV_FILE="$CONFIG_DIR/env.sh"
YB_HOME="${HOME}/.yieldingbear"

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi
YB_SH=""
for cand in \
  "${SCRIPT_DIR:+${SCRIPT_DIR}/yb.sh}" \
  "${HOME}/.openclaw/skills/yieldingbear/scripts/yb.sh" \
  "${HOME}/.hermes/skills/yieldingbear/scripts/yb.sh" \
  "${HOME}/.hermes/skills/openclaw-imports/yieldingbear/scripts/yb.sh" \
  "${YB_HOME}/bin/yb.sh"
do
  if [[ -n "$cand" && -f "$cand" ]]; then YB_SH="$cand"; break; fi
done

# ── Banner ─────────────────────────────────────────────────────────────────
hr
say "${BOLD}Yielding Bear Setup${RESET}  ${DIM}v${VERSION}${RESET}"
say "${DIM}Runtime: ${AGENT} · One API · 100+ models · agent SDK${RESET}"
hr
say ""
say "Grizzly Auto fits lean, mid or frontier models to each step: ${CYAN}${AUTO_MODEL}${RESET}"
say "OpenClaw plugin: ${CYAN}${PLUGIN_INSTALL}${RESET}"
say "                 ${CYAN}${PLUGIN_ENABLE}${RESET}"
say ""

existing_key=""
if [[ -s "$KEY_FILE" ]]; then existing_key="$(tr -d '[:space:]' < "$KEY_FILE" 2>/dev/null || true)"; fi

if [[ "$HAS_TTY" -eq 0 && -z "${YIELDINGBEAR_API_KEY:-}" && -z "$existing_key" ]]; then
  say "${BOLD}Non-Interactive Install${RESET}: no terminal and no API key."
  say "  1) Sign up:  ${CYAN}${OFFER_URL}${RESET}"
  say "  2) New key:  ${CYAN}${DASHBOARD_URL}${RESET}"
  say "  3) Re-run:   ${CYAN}YIELDINGBEAR_API_KEY=... bash install.sh --yes${RESET}"
  say "  Wallet agent? No key needed once x402 is live: see ${CYAN}${BASE_URL}/chains${RESET}"
  say "  and @yieldingbear/agent-sdk. Until then, use an API key."
  exit 2
fi

mkdir -p "$SECRETS_DIR" "$CONFIG_DIR" "$YB_HOME/secrets" "$YB_HOME/lib" "$YB_HOME/bin" 2>/dev/null \
  || die "Cannot create $SECRETS_DIR or $CONFIG_DIR"
chmod 700 "$SECRETS_DIR" "$YB_HOME/secrets" 2>/dev/null || true
chmod 700 "$CONFIG_DIR" 2>/dev/null || true

# ── Step 0: Account ────────────────────────────────────────────────────────
say "${BOLD}Step 0/4: Account${RESET}"
say "  Sign up / log in: ${CYAN}${OFFER_URL}${RESET}"
say "  ${DIM}CLI offer: \$10 off Grizzly Max for the first 3 months. Referral deals do not stack.${RESET}"
if [[ -z "${YIELDINGBEAR_API_KEY:-}" && -z "$existing_key" && "$HAS_TTY" -eq 1 ]]; then
  printf '%b' "Open signup in your browser now? [Y/n]: "
  open_ans=""; read_tty open_ans
  open_ans="$(printf '%s' "${open_ans:-y}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  if [[ "$open_ans" == "y" || "$open_ans" == "yes" ]]; then
    if open_url "$OFFER_URL"; then ok "Opened signup in your browser"
    else warn "Could not open a browser. Open: ${OFFER_URL}"; fi
  fi
fi
say ""

# ── Step 1: API key ────────────────────────────────────────────────────────
say "${BOLD}Step 1/4: API Key${RESET}"
say "Create or copy a key: ${CYAN}${DASHBOARD_URL}${RESET}"
api_key="${YIELDINGBEAR_API_KEY:-}"
if [[ -z "$api_key" && -n "$existing_key" ]]; then
  api_key="$existing_key"
  ok "Using saved key ${KEY_FILE}"
fi
if [[ -z "$api_key" ]]; then
  [[ "$HAS_TTY" -eq 1 ]] || die "No API key. Set YIELDINGBEAR_API_KEY or create one at ${DASHBOARD_URL}"
  printf '%b' "Paste API key (input hidden): "
  read_tty api_key -s
  echo
fi
api_key="$(printf '%s' "$api_key" | tr -d '[:space:]')"
[[ -n "$api_key" ]] || die "No API key. Create one at ${DASHBOARD_URL}"
valid_key "$api_key" || die "Key must start with grizzly_live_sk_ (legacy yb_live_sk_ or yb_test_sk_ also work)"

PLAN_TIER="unknown"; PLAN_LABEL="unknown"; PLAN_RPM=""
KEY_VERIFIED=0
code="$(auth_request GET "${BASE_URL}/plan" "$TMPD/plan.json" 20)"
case "$code" in
  200)
    KEY_VERIFIED=1
    if have_py; then
      plan_line="$(python3 - "$TMPD/plan.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1]))
print("|".join([str(j.get("tier") or "free"), str(j.get("rpm_limit") or ""), str(j.get("plan_label") or "Free")]))
PY
)"
      if [[ -n "$plan_line" ]]; then
        IFS='|' read -r PLAN_TIER PLAN_RPM PLAN_LABEL <<<"$plan_line"
      fi
    fi
    ok "Key works: plan ${PLAN_LABEL}${PLAN_RPM:+ (${PLAN_RPM} RPM)}"
    ;;
  401|403)
    die "Key rejected (HTTP ${code}). Create a new key at ${DASHBOARD_URL}"
    ;;
  *)
    warn "Could not verify the key right now (HTTP ${code}). Saving it; run yb.sh doctor later."
    ;;
esac

( umask 077; printf '%s\n' "$api_key" > "$KEY_FILE"; printf '%s\n' "$api_key" > "$YB_HOME/secrets/yieldingbear-token" )
chmod 600 "$KEY_FILE" "$YB_HOME/secrets/yieldingbear-token" 2>/dev/null || true
ok "Saved key to ${KEY_FILE} (mode 600)"
say ""

# ── Step 2: Plan ───────────────────────────────────────────────────────────
say "${BOLD}Step 2/4: Plan${RESET}"
AUTO_OK=0
PLAN_KIND="free"
case "$PLAN_TIER" in
  payg|pro|team|enterprise)
    AUTO_OK=1; PLAN_KIND="paid"
    ok "${PLAN_LABEL}: Grizzly Auto and the full catalog are available"
    ;;
  *)
    say "  1) Grizzly Max   ${DIM}\$99/mo, Auto routing, 60 RPM (\$10 off first 3 months via CLI offer)${RESET}"
    say "  2) Buy credits   ${DIM}pay as you go from \$10, never expire, 20 RPM${RESET}"
    say "  3) Stay free     ${DIM}free models only, 5 RPM (default)${RESET}"
    say "  0) Skip"
    plan_choice="${YIELDINGBEAR_PLAN:-}"
    if [[ -z "$plan_choice" && "$HAS_TTY" -eq 1 ]]; then
      printf '%b' "Choose ${DIM}[3]${RESET}: "
      read_tty plan_choice
    fi
    plan_choice="$(printf '%s' "${plan_choice:-3}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    case "$plan_choice" in
      1|max|pro|p|m)
        PLAN_KIND="max"; AUTO_OK=1
        if open_url "$MAX_OFFER_URL"; then ok "Opened pricing with the CLI offer"
        else warn "Upgrade at: ${MAX_OFFER_URL}"; fi
        ;;
      2|credits|c)
        PLAN_KIND="credits"; AUTO_OK=1
        if open_url "$CREDITS_URL"; then ok "Opened dashboard credits"
        else warn "Add credits at: ${CREDITS_URL}"; fi
        ;;
      0|skip|s) PLAN_KIND="skip"; say "${DIM}Skipped. Decide later at ${PRICING_URL}${RESET}" ;;
      *) PLAN_KIND="free"; ok "Free plan: pin a free model (Grizzly Auto needs Max or credits)" ;;
    esac
    ;;
esac
say ""

# ── Step 3: Routing ────────────────────────────────────────────────────────
say "${BOLD}Step 3/4: Routing${RESET}"
REC_HIGH="anthropic/claude-sonnet-4.6"; REC_MID="google/gemini-2.5-flash"; REC_LOW="$LEAN_FALLBACK"
FREE_IDS=""
if have_py; then
  if [[ "$(http_get "${SITE_URL}/api/public/routing-recommendations" "$TMPD/recs.json" 15)" == "200" ]]; then
    rec_lines="$(python3 - "$TMPD/recs.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1]))
print("|".join([j.get("high") or "", j.get("mid") or "", j.get("low") or ""]))
PY
)"
    if [[ -n "$rec_lines" ]]; then
      IFS='|' read -r r_high r_mid r_low <<<"$rec_lines"
      valid_model_id "${r_high:-}" && REC_HIGH="$r_high"
      valid_model_id "${r_mid:-}" && REC_MID="$r_mid"
      valid_model_id "${r_low:-}" && REC_LOW="$r_low"
    fi
  fi
  if [[ "$(http_get "${BASE_URL}/models" "$TMPD/models.json" 25)" == "200" ]]; then
    FREE_IDS="$(python3 - "$TMPD/models.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1]))
rows = (j.get("yieldingbear") or {}).get("data") or j.get("data") or []
print(" ".join(str(m["id"]) for m in rows if m.get("is_free") is True and m.get("id")))
PY
)"
  fi
fi
LEAN_MODEL="$REC_LOW"
if [[ -n "$FREE_IDS" && " $FREE_IDS " != *" $REC_LOW "* ]] && valid_model_id "${FREE_IDS%% *}"; then
  LEAN_MODEL="${FREE_IDS%% *}"
  warn "Recommended lean model ${REC_LOW} is not in the free catalog; using ${LEAN_MODEL}"
fi
say "  Grizzly tiers: frontier ${CYAN}${REC_HIGH}${RESET} · mid ${CYAN}${REC_MID}${RESET} · lean ${CYAN}${REC_LOW}${RESET}"

ROUTING_MODE="manual"; chosen_model="$LEAN_MODEL"
if [[ "$AUTO_OK" -eq 1 ]]; then ROUTING_MODE="auto"; chosen_model="$AUTO_MODEL"; fi

env_mode="$(printf '%s' "${YIELDINGBEAR_ROUTING_MODE:-}" | tr '[:upper:]' '[:lower:]')"
if [[ -n "$env_mode" || -n "${YIELDINGBEAR_DEFAULT_MODEL:-}" ]]; then
  case "$env_mode" in
    auto|a) ROUTING_MODE="auto"; chosen_model="$AUTO_MODEL" ;;
    manual|man|m) ROUTING_MODE="manual"; chosen_model="$LEAN_MODEL" ;;
  esac
  if [[ -n "${YIELDINGBEAR_DEFAULT_MODEL:-}" ]]; then
    valid_model_id "$YIELDINGBEAR_DEFAULT_MODEL" || die "Invalid YIELDINGBEAR_DEFAULT_MODEL"
    chosen_model="$YIELDINGBEAR_DEFAULT_MODEL"
    if [[ -z "$env_mode" ]]; then
      if [[ "$chosen_model" == "$AUTO_MODEL" || "$chosen_model" == yieldingbear/grizzly-1.0g* ]]; then ROUTING_MODE="auto"
      else ROUTING_MODE="manual"; fi
    fi
  fi
  ok "From environment: routing ${ROUTING_MODE}, model ${chosen_model}"
elif [[ "$HAS_TTY" -eq 1 ]]; then
  if [[ "$AUTO_OK" -eq 1 ]]; then
    say "  1) Grizzly Auto  ${DIM}${AUTO_MODEL}: Grizzly picks per request (default)${RESET}"
    say "  2) Pin a model   ${DIM}you choose; agents can still compare with yb.sh options${RESET}"
    printf '%b' "Routing ${DIM}[1]${RESET}: "
    rm_choice=""; read_tty rm_choice
    case "$(printf '%s' "$rm_choice" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')" in
      2|m|manual|pin) ROUTING_MODE="manual" ;;
      *) ROUTING_MODE="auto"; chosen_model="$AUTO_MODEL" ;;
    esac
  fi
  if [[ "$ROUTING_MODE" == "manual" ]]; then
    say "  Pin: ${BOLD}l${RESET}=lean ${LEAN_MODEL}  ${BOLD}m${RESET}=mid ${REC_MID}  ${BOLD}h${RESET}=frontier ${REC_HIGH}  or type a model id"
    if [[ "$AUTO_OK" -eq 0 ]]; then say "  ${DIM}Free plan: free models only (yb.sh models --free).${RESET}"; fi
    printf '%b' "Model ${DIM}[l]${RESET}: "
    pick=""; read_tty pick
    pick="$(printf '%s' "$pick" | tr -d '[:space:]')"
    case "$pick" in
      ""|l|L) chosen_model="$LEAN_MODEL" ;;
      m|M) chosen_model="$REC_MID" ;;
      h|H) chosen_model="$REC_HIGH" ;;
      *) if valid_model_id "$pick"; then chosen_model="$pick"; else warn "Invalid id; using ${LEAN_MODEL}"; chosen_model="$LEAN_MODEL"; fi ;;
    esac
  fi
fi
if [[ "$ROUTING_MODE" == "auto" ]]; then ok "Grizzly Auto: ${BOLD}${chosen_model}${RESET}"
else ok "Pinned: ${BOLD}${chosen_model}${RESET}"; fi

# ── Step 4: Smoke (before writing config, so a 402 can fall back to lean) ──
say ""
say "${BOLD}Step 4/4: Smoke${RESET}"
smoke_body() {
  printf '{"model":"%s","messages":[{"role":"user","content":"Reply with exactly: ready"}],"max_tokens":32}' "$1"
}
SMOKE_OK=0
if [[ "$SKIP_SMOKE" == "1" ]]; then
  SMOKE_OK=1; say "  ${DIM}Skipped (--skip-smoke).${RESET}"
else
  say "  model ${CYAN}${chosen_model}${RESET}"
  smoke_code="$(auth_request POST "${BASE_URL}/chat/completions" "$TMPD/smoke.json" 90 "$(smoke_body "$chosen_model")")"
  if [[ "$smoke_code" == "402" && "$chosen_model" != "$LEAN_MODEL" ]]; then
    warn "HTTP 402: ${chosen_model} needs Grizzly Max or credits. Trying lean ${LEAN_MODEL}..."
    smoke_code="$(auth_request POST "${BASE_URL}/chat/completions" "$TMPD/smoke.json" 90 "$(smoke_body "$LEAN_MODEL")")"
    if [[ "$smoke_code" == "200" || "$smoke_code" == "201" ]]; then
      ROUTING_MODE="manual"; chosen_model="$LEAN_MODEL"
      warn "Pinned lean ${chosen_model} for now. After adding credits or Max: yb.sh set-routing auto"
    fi
  fi
  case "$smoke_code" in
    200|201)
      SMOKE_OK=1
      reply=""
      if have_py; then
        reply="$(python3 - "$TMPD/smoke.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1]))
c = (j.get("choices") or [{}])[0]
t = (c.get("message") or {}).get("content") or ""
if isinstance(t, list):
    t = "".join(str(x) for x in t)
print((t or "").strip().replace("\n", " ")[:80])
PY
)"
      fi
      if [[ -n "$reply" ]]; then ok "Smoke: ${reply}"; else ok "Smoke: HTTP ${smoke_code}"; fi
      ;;
    402) warn "Smoke HTTP 402: this model needs Grizzly Max or credits" ;;
    429) warn "Smoke HTTP 429: rate limit or free daily cap; try again later" ;;
    *) warn "Smoke HTTP ${smoke_code}" ;;
  esac
fi
say ""

# ── Write config ───────────────────────────────────────────────────────────
umask 077
if have_py; then
  python3 - "$CONFIG_FILE" "$VERSION" "$BASE_URL" "$ROUTING_MODE" "$chosen_model" "$AUTO_MODEL" \
    "$LEAN_MODEL" "$REC_HIGH" "$REC_MID" "$REC_LOW" "$KEY_FILE" "$AGENT" "$PLAN_TIER" "$PLAN_LABEL" "$PLAN_KIND" <<'PY'
import json, sys
(path, version, base, mode, model, auto_model, lean, high, mid, low,
 key_file, runtime, tier, label, kind) = sys.argv[1:16]
cfg = {
    "version": version,
    "base_url": base,
    "routing_mode": mode,
    "default_model": model,
    "auto_model": auto_model,
    "lean_model": lean,
    "fallback_models": [lean],
    "recommended_tiers": {"high": high, "mid": mid, "low": low},
    "key_file": key_file,
    "runtime": runtime,
    "plan_tier": tier,
    "plan_label": label,
    "plan_kind": kind,
    "signup_offer": "cli10x3",
    "agent_manifest": base + "/agent",
}
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY
else
  printf '{\n  "version": "%s",\n  "base_url": "%s",\n  "routing_mode": "%s",\n  "default_model": "%s",\n  "auto_model": "%s",\n  "lean_model": "%s",\n  "key_file": "%s",\n  "runtime": "%s",\n  "plan_kind": "%s"\n}\n' \
    "$VERSION" "$BASE_URL" "$ROUTING_MODE" "$chosen_model" "$AUTO_MODEL" "$LEAN_MODEL" "$KEY_FILE" "$AGENT" "$PLAN_KIND" > "$CONFIG_FILE"
fi
chmod 600 "$CONFIG_FILE" 2>/dev/null || true
cp "$CONFIG_FILE" "$YB_HOME/yieldingbear.json" 2>/dev/null || true

cat > "$ENV_FILE" <<EOF
# Yielding Bear: generated by install.sh ${VERSION}. Source this file; it reads the key from disk.
export YIELDINGBEAR_API_KEY="\$(cat '${KEY_FILE}' 2>/dev/null)"
export YB_API_KEY="\$YIELDINGBEAR_API_KEY"
export YIELDINGBEAR_BASE_URL="${BASE_URL}"
export YIELDINGBEAR_SITE_URL="${SITE_URL}"
export YIELDINGBEAR_DEFAULT_MODEL="${chosen_model}"
export YIELDINGBEAR_ROUTING_MODE="${ROUTING_MODE}"
EOF
chmod 600 "$ENV_FILE" 2>/dev/null || true
cp "$ENV_FILE" "$YB_HOME/env.sh" 2>/dev/null || true
ok "Wrote ${CONFIG_FILE}"
ok "Wrote ${ENV_FILE}"

# ── Agent runtime wiring ───────────────────────────────────────────────────
RUNTIME_FILES_CHANGED=""

write_hermes_runtime() {
  local home="${HERMES_HOME:-$HOME/.hermes}"
  local cfg="${home}/config.yaml"
  [[ -f "$cfg" ]] || { warn "No Hermes config.yaml; key + env written only"; return 0; }
  cp -p "$cfg" "${cfg}.bak.yb-install" 2>/dev/null || true
  YB_INSTALL_KEY="$api_key" python3 - "$cfg" "$BASE_URL" "$chosen_model" <<'PY' || return 1
import os, re, sys, pathlib
cfg_path, base_url, model = sys.argv[1:4]
api_key = os.environ["YB_INSTALL_KEY"]
p = pathlib.Path(cfg_path)
text = p.read_text()
entry = (
    "  - name: yieldingbear\n"
    f"    base_url: {base_url}\n"
    f"    api_key: '{api_key}'\n"
    "    api_mode: chat_completions\n"
)
if re.search(r'(?m)^\s*-\s*name:\s*yieldingbear\s*$', text):
    text = re.sub(
        r'(?ms)^(\s*-\s*name:\s*yieldingbear\s*\n)(.*?)(?=^\s*-\s*name:|\Z|^[a-zA-Z#])',
        lambda _m: entry, text, count=1)
elif re.search(r'(?m)^custom_providers:\s*$', text):
    text = re.sub(r'(?m)^custom_providers:\s*$', lambda _m: "custom_providers:\n" + entry.rstrip(), text, count=1)
else:
    text = text.rstrip() + "\n\ncustom_providers:\n" + entry
marker = "# yb-install-managed-model"
block = (
    f"{marker}\n"
    "# Provider yieldingbear installed. To route Hermes through Yielding Bear:\n"
    "#   model.provider: yieldingbear\n"
    f"#   model.default: {model}\n"
    f"#   model.base_url: {base_url}\n"
)
if marker in text:
    text = re.sub(r'(?ms)# yb-install-managed-model.*?(?=\n[a-zA-Z]|\Z)', lambda _m: block.rstrip() + "\n", text, count=1)
else:
    text = text.rstrip() + "\n\n" + block
p.write_text(text)
PY
  RUNTIME_FILES_CHANGED="${RUNTIME_FILES_CHANGED}${cfg}"$'\n'
  local envf="${home}/.env"
  ( umask 077; touch "$envf" )
  YB_INSTALL_KEY="$api_key" python3 - "$envf" "$BASE_URL" "$chosen_model" <<'PY' || return 1
import os, re, sys, pathlib
p, base, model = sys.argv[1:4]
key = os.environ["YB_INSTALL_KEY"]
path = pathlib.Path(p)
t = path.read_text() if path.exists() else ""
def upsert(t, k, v):
    if re.search(rf'(?m)^{re.escape(k)}=', t):
        return re.sub(rf'(?m)^{re.escape(k)}=.*$', lambda _m: f'{k}={v}', t, count=1)
    return (t.rstrip() + "\n" if t.strip() else "") + f"{k}={v}\n"
for k, v in (("YIELDINGBEAR_API_KEY", key), ("YB_API_KEY", key),
             ("YIELDINGBEAR_BASE_URL", base), ("YIELDINGBEAR_DEFAULT_MODEL", model)):
    t = upsert(t, k, v)
path.write_text(t)
PY
  chmod 600 "$envf" 2>/dev/null || true
  RUNTIME_FILES_CHANGED="${RUNTIME_FILES_CHANGED}${envf}"$'\n'
  ok "Hermes provider yieldingbear in ${cfg}"
  say "  ${DIM}Use it: model.provider=yieldingbear model.default=${chosen_model}${RESET}"
}

write_openclaw_runtime() {
  local cfg="${OPENCLAW_HOME:-$HOME/.openclaw}/openclaw.json"
  [[ -f "$cfg" ]] || { warn "No openclaw.json; key + env written only"; return 0; }
  cp -p "$cfg" "${cfg}.bak.yb-install" 2>/dev/null || true
  YB_INSTALL_KEY="$api_key" python3 - "$cfg" "$BASE_URL" "$chosen_model" "$AUTO_MODEL" "$LEAN_MODEL" <<'PY' || return 1
import json, os, sys, pathlib
cfg_path, base_url, model, auto_model, lean_model = sys.argv[1:6]
api_key = os.environ["YB_INSTALL_KEY"]
p = pathlib.Path(cfg_path)
data = json.loads(p.read_text())
def row(mid):
    return {
        "id": mid,
        "name": "Grizzly Auto" if mid == auto_model else mid,
        "reasoning": True,
        "input": ["text"],
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        "contextWindow": 200000,
        "maxTokens": 8192,
    }
ids = []
for mid in (model, auto_model, lean_model):
    if mid and mid not in ids:
        ids.append(mid)
providers = data.setdefault("models", {}).setdefault("providers", {})
providers["yieldingbear"] = {
    "baseUrl": base_url,
    "api": "openai-completions",
    "authHeader": True,
    "apiKey": api_key,
    "models": [row(m) for m in ids],
}
profiles = data.setdefault("auth", {}).setdefault("profiles", {})
if isinstance(profiles, dict):
    profiles["yieldingbear"] = {"provider": "yieldingbear", "apiKey": api_key}
defaults = data.setdefault("agents", {}).setdefault("defaults", {})
defaults["yieldingbearRecommended"] = f"yieldingbear/{model}"
if os.environ.get("YIELDINGBEAR_SET_DEFAULT", "").strip().lower() in ("1", "true", "yes"):
    defaults["model"] = {"primary": f"yieldingbear/{model}"}
p.write_text(json.dumps(data, indent=2) + "\n")
PY
  RUNTIME_FILES_CHANGED="${RUNTIME_FILES_CHANGED}${cfg}"$'\n'
  ok "OpenClaw provider yieldingbear in ${cfg}"
  say "  ${DIM}Primary model unchanged. YIELDINGBEAR_SET_DEFAULT=1 sets yieldingbear/${chosen_model}${RESET}"
  say "  Per-turn routing hook: ${CYAN}${PLUGIN_INSTALL}${RESET}"
  say "                         ${CYAN}${PLUGIN_ENABLE}${RESET}"
}

say ""
say "${BOLD}Agent Runtime${RESET}"
if [[ "$SKIP_RUNTIME" == "1" ]]; then
  say "  ${DIM}Skipped (--skip-runtime).${RESET}"
elif ! have_py; then
  warn "python3 not found: Hermes/OpenClaw config not edited. Source ${ENV_FILE} instead."
else
  case "$AGENT" in
    hermes) write_hermes_runtime || warn "Hermes config update had issues (backup: config.yaml.bak.yb-install)" ;;
    openclaw) write_openclaw_runtime || warn "OpenClaw config update had issues (backup: openclaw.json.bak.yb-install)" ;;
    *) say "  ${DIM}No Hermes/OpenClaw home found: key + env written only.${RESET}" ;;
  esac
  if [[ -n "$RUNTIME_FILES_CHANGED" ]]; then
    say "  Files changed (backups end in .bak.yb-install):"
    printf '%s' "$RUNTIME_FILES_CHANGED" | while IFS= read -r f; do if [[ -n "$f" ]]; then say "    - ${f}"; fi; done
  fi
fi

# ── CLI + SDK files ────────────────────────────────────────────────────────
if [[ -n "$YB_SH" ]]; then
  if [[ "$YB_SH" != "${YB_HOME}/bin/yb.sh" ]]; then cp "$YB_SH" "${YB_HOME}/bin/yb.sh" 2>/dev/null || true; fi
  if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/install.sh" ]]; then cp "${SCRIPT_DIR}/install.sh" "${YB_HOME}/bin/install.sh" 2>/dev/null || true; fi
else
  if curl -fsSL -m 20 "$YB_SH_URL" -o "$TMPD/yb.sh" 2>/dev/null \
    && head -n 1 "$TMPD/yb.sh" | grep -q '^#!/usr/bin/env bash' \
    && grep -q 'Yielding Bear' "$TMPD/yb.sh" && bash -n "$TMPD/yb.sh" 2>/dev/null; then
    cp "$TMPD/yb.sh" "${YB_HOME}/bin/yb.sh"
    ok "CLI: ${YB_HOME}/bin/yb.sh"
  fi
fi
if [[ -f "${YB_HOME}/bin/yb.sh" ]]; then
  chmod 755 "${YB_HOME}/bin/yb.sh" 2>/dev/null || true
  YB_SH="${YB_SH:-${YB_HOME}/bin/yb.sh}"
fi
if have_py && curl -fsSL -m 20 "${SITE_URL}/sdk/yieldingbear.py" -o "${YB_HOME}/lib/yieldingbear.py" 2>/dev/null; then
  ok "Python SDK: ${YB_HOME}/lib/yieldingbear.py"
fi
if command -v node >/dev/null 2>&1 && curl -fsSL -m 20 "${SITE_URL}/sdk/yieldingbear.mjs" -o "${YB_HOME}/lib/yieldingbear.mjs" 2>/dev/null; then
  ok "Node SDK: ${YB_HOME}/lib/yieldingbear.mjs"
fi

# ── Doctor ──────────────────────────────────────────────────────────────
DOCTOR_OK=1
say ""
if [[ -n "$YB_SH" && -f "$YB_SH" ]]; then
  say "${BOLD}Doctor${RESET}  ${DIM}${YB_SH}${RESET}"
  if YIELDINGBEAR_API_KEY="$api_key" YIELDINGBEAR_SITE_URL="$SITE_URL" YIELDINGBEAR_BASE_URL="$BASE_URL" \
    bash "$YB_SH" doctor --no-chat; then
    ok "Doctor passed"
  else
    DOCTOR_OK=0; warn "Doctor reported failures"
  fi
else
  say "${BOLD}Checks${RESET}"
  cat_code="$(http_get "${BASE_URL}/models" "$TMPD/cat.json" 25)"
  if [[ "$cat_code" == "200" ]]; then ok "Catalog reachable"; else DOCTOR_OK=0; warn "Catalog HTTP ${cat_code}"; fi
  ch_code="$(http_get "${BASE_URL}/chains" "$TMPD/chains.json" 20)"
  if [[ "$ch_code" == "200" ]] && grep -q '"x402":true' "$TMPD/chains.json" 2>/dev/null; then
    ok "x402 USDC pay-per-call is live (see ${BASE_URL}/chains)"
  else
    say "  x402 not enabled yet, use an API key"
  fi
fi

say ""; hr
if [[ "$SMOKE_OK" -eq 1 && "$DOCTOR_OK" -eq 1 ]]; then say "${BOLD}Ready${RESET}"
else
  say "${BOLD}Installed With Warnings${RESET}"
  if [[ "$SMOKE_OK" -ne 1 ]]; then say "  - smoke call failed (402 = needs Max or credits; 429 = rate limit)"; fi
  if [[ "$DOCTOR_OK" -ne 1 ]]; then say "  - doctor failed (see above)"; fi
fi
say "  key      ${KEY_FILE}"
say "  config   ${CONFIG_FILE}"
say "  plan     ${PLAN_LABEL}"
say "  routing  ${ROUTING_MODE} (${chosen_model})"
say "  api      ${BASE_URL}"
say ""
say "Load env:   ${CYAN}source ${ENV_FILE}${RESET}"
if [[ -n "$YB_SH" ]]; then
  say "Doctor:     ${CYAN}bash ${YB_SH} doctor${RESET}"
  say "Decide:     ${CYAN}bash ${YB_SH} options \"<prompt>\"${RESET}  ${DIM}(rank models for one step)${RESET}"
  say "Routing:    ${CYAN}bash ${YB_SH} set-routing auto|manual [model]${RESET}"
  say "Wallets:    ${CYAN}bash ${YB_SH} x402${RESET}  ${DIM}(x402 USDC pay-per-call status)${RESET}"
fi
say "Any OpenAI SDK: base URL ${BASE_URL}, model ${chosen_model}"
say "Docs:       ${CYAN}${SITE_URL}/docs${RESET} · Agents: ${CYAN}${SITE_URL}/for-agents${RESET}"
hr
if [[ "$SMOKE_OK" -ne 1 || "$DOCTOR_OK" -ne 1 ]]; then exit 1; fi
