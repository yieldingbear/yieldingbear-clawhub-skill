#!/usr/bin/env bash
# Yielding Bear skill CLI: status, doctor, models, routing, agent options/decide,
# x402 quote + chain status, smoke.
# Usage: yb.sh <command> [args]   (yb.sh help for the list)
#
# Keys are read from YIELDINGBEAR_API_KEY / YB_API_KEY or the mode-600 key file
# written by install.sh. Keys are never printed and never passed on a command
# line (curl reads the Authorization header from stdin).
set -euo pipefail

VERSION="2.6.0"
SITE_URL="${YIELDINGBEAR_SITE_URL:-https://yieldingbear.com}"
BASE_URL="${YIELDINGBEAR_BASE_URL:-${SITE_URL}/api/v1}"
AUTO_MODEL="yieldingbear/grizzly-max"
LEAN_MODEL_FALLBACK="nvidia/nemotron-3.5-lightning"
DASHBOARD_URL="${SITE_URL}/dashboard?tab=developer"

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/yb.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT

have_py() { command -v python3 >/dev/null 2>&1; }

# ── Paths + key ────────────────────────────────────────────────────────────
resolve_paths() {
  if [[ -n "${HERMES_HOME:-}" || -d "${HOME}/.hermes" ]]; then
    ROOT="${HERMES_HOME:-$HOME/.hermes}"; RUNTIME=hermes
    CONFIG_DIR="${ROOT}/config"
  elif [[ -n "${OPENCLAW_HOME:-}" || -d "${HOME}/.openclaw" ]]; then
    ROOT="${OPENCLAW_HOME:-$HOME/.openclaw}"; RUNTIME=openclaw
    CONFIG_DIR="${ROOT}/config"
  else
    ROOT="${HOME}/.config/yieldingbear"; RUNTIME=shell
    CONFIG_DIR="${ROOT}"
  fi
  KEY_FILE="${ROOT}/secrets/yieldingbear-token"
  CONFIG_FILE="${CONFIG_DIR}/yieldingbear.json"
  ENV_FILE="${CONFIG_DIR}/env.sh"
  MIRROR_KEY_FILE="${HOME}/.yieldingbear/secrets/yieldingbear-token"
}

KEY=""
KEY_SOURCE=""
load_key() {
  resolve_paths
  KEY=""; KEY_SOURCE=""
  if [[ -n "${YIELDINGBEAR_API_KEY:-}" ]]; then
    KEY="$YIELDINGBEAR_API_KEY"; KEY_SOURCE="env YIELDINGBEAR_API_KEY"
  elif [[ -n "${YB_API_KEY:-}" ]]; then
    KEY="$YB_API_KEY"; KEY_SOURCE="env YB_API_KEY"
  elif [[ -s "$KEY_FILE" ]]; then
    KEY="$(tr -d '[:space:]' < "$KEY_FILE")"; KEY_SOURCE="$KEY_FILE"
  elif [[ -s "$MIRROR_KEY_FILE" ]]; then
    KEY="$(tr -d '[:space:]' < "$MIRROR_KEY_FILE")"; KEY_SOURCE="$MIRROR_KEY_FILE"
  fi
  KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
}

key_prefix() {
  case "$1" in
    grizzly_live_sk_*) printf 'grizzly_live_sk_' ;;
    yb_live_sk_*) printf 'yb_live_sk_' ;;
    yb_test_sk_*) printf 'yb_test_sk_' ;;
    grizzly_wallet_*) printf 'grizzly_wallet_' ;;
    *) printf 'unknown-prefix' ;;
  esac
}

key_shape_ok() {
  [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  case "$1" in
    grizzly_live_sk_*|yb_live_sk_*|yb_test_sk_*|grizzly_wallet_*) return 0 ;;
    *) return 1 ;;
  esac
}

# ── HTTP helpers (never put the key in argv) ───────────────────────────────
# http_get <url> <outfile> [timeout]  → prints status code (000 on network error)
http_get() {
  local code
  code="$(curl -sS -m "${3:-20}" -o "$2" -w '%{http_code}' \
    -H 'Accept: application/json' "$1" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

# http_post_json <url> <body> <outfile> [timeout] [headerfile]  (no auth)
http_post_json() {
  local code
  code="$(curl -sS -m "${4:-30}" -o "$3" -w '%{http_code}' \
    ${5:+-D "$5"} -X POST -H 'Content-Type: application/json' \
    -H 'Accept: application/json' --data-binary "$2" "$1" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

# auth_request <method> <url> <outfile> <timeout> [body] [headerfile] [extra header]
auth_request() {
  local method="$1" url="$2" out="$3" tmo="$4" body="${5:-}" hdr="${6:-}" extra="${7:-}"
  local code
  if ! key_shape_ok "$KEY"; then printf '000'; return 0; fi
  if [[ -n "$body" ]]; then
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$KEY" | curl -K - -sS -m "$tmo" \
      -o "$out" -w '%{http_code}' ${hdr:+-D "$hdr"} ${extra:+-H "$extra"} -X "$method" \
      -H 'Content-Type: application/json' -H 'Accept: application/json' \
      --data-binary "$body" "$url" 2>/dev/null || true)"
  else
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$KEY" | curl -K - -sS -m "$tmo" \
      -o "$out" -w '%{http_code}' ${hdr:+-D "$hdr"} -X "$method" \
      -H 'Accept: application/json' "$url" 2>/dev/null || true)"
  fi
  printf '%s' "${code:-000}"
}

# JSON string escape (no python needed).
json_escape() {
  local s
  s="$(printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037')"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

valid_model_id() { [[ "$1" =~ ^[A-Za-z0-9._:/-]{3,200}$ ]]; }

cfg_get() {
  local field="$1"
  [[ -f "$CONFIG_FILE" ]] && have_py || return 0
  python3 - "$CONFIG_FILE" "$field" <<'PY' 2>/dev/null || true
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    v = None
if v is not None:
    print(v)
PY
}

# Live lean (free) default: Grizzly low tier from routing recommendations.
lean_model() {
  local code
  code="$(http_get "${SITE_URL}/api/public/routing-recommendations" "$TMPD/recs.json" 15)"
  if [[ "$code" == "200" ]] && have_py; then
    python3 - "$TMPD/recs.json" <<'PY' 2>/dev/null && return 0
import json, sys
j = json.load(open(sys.argv[1]))
low = j.get("low")
if not low:
    sys.exit(1)
print(low)
PY
  fi
  printf '%s\n' "$LEAN_MODEL_FALLBACK"
}

# ── status ─────────────────────────────────────────────────────────────────
cmd_status() {
  load_key
  echo "Yielding Bear CLI  v${VERSION}"
  echo "  runtime:  ${RUNTIME}"
  echo "  api:      ${BASE_URL}"
  echo "  key file: ${KEY_FILE}"
  if [[ -n "$KEY" ]]; then
    echo "  key:      set ($(key_prefix "$KEY")…, ${#KEY} chars) from ${KEY_SOURCE}"
  else
    echo "  key:      not set (optional for options/quote/x402; needed for API-key calls)"
  fi
  if [[ -f "$CONFIG_FILE" ]]; then
    echo "  config:   ${CONFIG_FILE}"
    echo "  routing:  $(cfg_get routing_mode || true)"
    echo "  model:    $(cfg_get default_model || true)"
    echo "  plan:     $(cfg_get plan_label || true)"
  else
    echo "  config:   (missing: run yb.sh install)"
  fi
}

# ── doctor ─────────────────────────────────────────────────────────────────
N_OK=0; N_WARN=0; N_FAIL=0
d_ok()   { N_OK=$((N_OK + 1));     echo "  OK   $*"; }
d_warn() { N_WARN=$((N_WARN + 1)); echo "  WARN $*"; }
d_fail() { N_FAIL=$((N_FAIL + 1)); echo "  FAIL $*"; }
d_info() { echo "  INFO $*"; }
d_skip() { echo "  SKIP $*"; }

x402_summary() {
  # Prints one line: "enabled <chains>" | "disabled" | "unknown <code>"
  local code
  code="$(http_get "${BASE_URL}/chains" "$TMPD/chains.json" 20)"
  if [[ "$code" != "200" ]]; then printf 'unknown %s\n' "$code"; return 0; fi
  if ! have_py; then
    if grep -q '"x402":true' "$TMPD/chains.json"; then printf 'enabled (see /api/v1/chains)\n'
    else printf 'disabled\n'; fi
    return 0
  fi
  python3 - "$TMPD/chains.json" <<'PY' 2>/dev/null || printf 'unknown parse\n'
import json, sys
j = json.load(open(sys.argv[1]))
on = [c.get("chain") for c in (j.get("chains") or []) if c.get("x402") is True]
wallet = (j.get("wallet_auth") or {}).get("enabled")
default = j.get("default_chain")
if on:
    print("enabled", ",".join(on), "default=" + str(default or "none"), "wallet_sign_in=" + str(bool(wallet)).lower())
else:
    print("disabled", "default=" + str(default or "none"), "wallet_sign_in=" + str(bool(wallet)).lower())
PY
}

cmd_doctor() {
  local do_chat=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-chat) do_chat=0 ;;
      -h|--help) echo "Usage: yb.sh doctor [--no-chat]"; return 0 ;;
      *) echo "Unknown doctor flag: $1" >&2; return 2 ;;
    esac
    shift
  done
  cmd_status
  echo ""
  echo "Checks:"
  local lean code
  lean="$(lean_model)"

  # 1. Live catalog
  code="$(http_get "${BASE_URL}/models" "$TMPD/models.json" 25)"
  if [[ "$code" == "200" ]]; then
    if have_py; then
      local cat_line
      cat_line="$(python3 - "$TMPD/models.json" "$lean" <<'PY' 2>/dev/null || echo "parse-error"
import json, sys
j = json.load(open(sys.argv[1])); lean = sys.argv[2]
rows = (j.get("yieldingbear") or {}).get("data") or j.get("data") or []
free = [m.get("id") for m in rows if m.get("is_free") is True]
print(f"{len(rows)} {len(free)} {'yes' if lean in free else 'no'}")
PY
)"
      if [[ "$cat_line" == "parse-error" ]]; then
        d_warn "catalog returned 200 but could not be parsed"
      else
        local n_rows n_free lean_ok
        read -r n_rows n_free lean_ok <<<"$cat_line"
        if [[ "${n_rows:-0}" -gt 0 ]]; then d_ok "catalog: ${n_rows} models, ${n_free} free (GET /api/v1/models)"
        else d_fail "catalog is empty"; fi
        if [[ "$lean_ok" == "yes" ]]; then d_ok "lean default ${lean} is live and free"
        else d_warn "lean default ${lean} not in the free catalog (pin another with yb.sh models --free)"; fi
      fi
    else
      d_ok "catalog reachable (install python3 for counts)"
    fi
  else
    d_fail "GET /api/v1/models HTTP ${code}"
  fi

  # 2. Grizzly routing tiers
  code="$(http_get "${SITE_URL}/api/health/grizzly-routing" "$TMPD/route.json" 15)"
  if [[ "$code" == "200" ]] && have_py; then
    local rline
    rline="$(python3 - "$TMPD/route.json" <<'PY' 2>/dev/null || echo "?"
import json, sys
j = json.load(open(sys.argv[1])); t = j.get("tiers") or {}
m = lambda k: (t.get(k) or {}).get("model") or "?"
print(("ok" if j.get("ok") else "degraded"), f"frontier={m('high')} mid={m('mid')} lean={m('low')}")
PY
)"
    case "$rline" in
      ok\ *) d_ok "Grizzly Auto tiers: ${rline#ok }" ;;
      *) d_warn "Grizzly Auto tiers: ${rline}" ;;
    esac
  elif [[ "$code" == "200" ]]; then
    d_ok "Grizzly routing health reachable"
  else
    d_warn "Grizzly routing health HTTP ${code} (non-blocking)"
  fi

  # 3. Model routing health (upstream fallbacks, free-tier guards)
  code="$(http_get "${SITE_URL}/api/health/model-routing" "$TMPD/mr.json" 15)"
  if [[ "$code" == "200" ]] && have_py; then
    local mline
    mline="$(python3 - "$TMPD/mr.json" <<'PY' 2>/dev/null || echo "? unparsed"
import json, sys
j = json.load(open(sys.argv[1])); w = j.get("warnings") or []
print(("ok" if j.get("ok") else "degraded"), f"warnings={len(w)}", ("; ".join(str(x) for x in w[:3]) if w else ""))
PY
)"
    case "$mline" in
      ok\ warnings=0*) d_ok "model routing health ok" ;;
      *) d_warn "model routing health: ${mline}" ;;
    esac
  elif [[ "$code" == "200" ]]; then
    d_ok "model routing health reachable"
  else
    d_warn "model routing health HTTP ${code} (non-blocking)"
  fi

  # 4. Agent options (decide) endpoint: free, no auth, no upstream call
  code="$(http_post_json "${BASE_URL}/agent/options" \
    '{"messages":[{"role":"user","content":"ping"}],"max_tokens":16}' "$TMPD/opt.json" 20)"
  if [[ "$code" == "200" ]]; then
    local rec=""
    if have_py; then
      rec="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("recommended") or "none")' "$TMPD/opt.json" 2>/dev/null || true)"
    fi
    d_ok "agent options: POST /api/v1/agent/options (recommended ${rec:-?})"
  elif [[ "$code" == "429" ]]; then
    d_warn "agent options rate-limited (HTTP 429), try again in a minute"
  else
    d_warn "agent options HTTP ${code}"
  fi

  # 5. x402 pay-per-call availability
  local xs
  xs="$(x402_summary)"
  case "$xs" in
    enabled\ *) d_ok "x402 USDC pay-per-call: ${xs#enabled }" ;;
    disabled*) d_info "x402 not enabled yet, use an API key (${xs#disabled })" ;;
    *) d_warn "x402 status unknown (/api/v1/chains: ${xs#unknown })" ;;
  esac

  # 6. Key checks
  load_key
  if [[ -z "$KEY" ]]; then
    d_skip "key checks: no API key. Set YIELDINGBEAR_API_KEY or run: yb.sh install"
  elif ! key_shape_ok "$KEY"; then
    d_fail "key has an unexpected format (want grizzly_live_sk_…, legacy yb_live_sk_…)"
  else
    code="$(auth_request GET "${BASE_URL}/plan" "$TMPD/plan.json" 20)"
    case "$code" in
      200)
        local pline="?"
        if have_py; then
          pline="$(python3 - "$TMPD/plan.json" <<'PY' 2>/dev/null || echo "?"
import json, sys
j = json.load(open(sys.argv[1]))
a = j.get("allowance") or {}
extra = ""
if a.get("grant_usd"):
    extra = f", included ${a.get('remaining_usd', 0):.2f} of ${a.get('grant_usd'):.2f} left"
print(f"{j.get('plan_label') or j.get('tier')} ({j.get('rpm_limit')} RPM{extra})")
PY
)"
        fi
        d_ok "key accepted, plan ${pline} (GET /api/v1/plan)"
        ;;
      401|403) d_fail "key rejected (HTTP ${code}). New key: ${DASHBOARD_URL}" ;;
      429) d_warn "key check rate-limited (HTTP 429)" ;;
      *) d_warn "key check HTTP ${code}" ;;
    esac
    if [[ "$do_chat" -eq 1 && "$code" == "200" ]]; then
      code="$(auth_request POST "${BASE_URL}/chat/completions" "$TMPD/chat.json" 90 \
        "{\"model\":\"$(json_escape "$lean")\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with: ok\"}],\"max_tokens\":32}")"
      case "$code" in
        200|201) d_ok "chat on lean model ${lean} (HTTP ${code})" ;;
        402) d_warn "chat HTTP 402: wallet or plan blocks this model" ;;
        429) d_warn "chat rate-limited or free daily cap reached (HTTP 429)" ;;
        5*) d_warn "chat upstream HTTP ${code}; key and config may still be fine" ;;
        *) d_warn "chat HTTP ${code}" ;;
      esac
    fi
  fi

  echo ""
  echo "Summary: ${N_OK} ok, ${N_WARN} warn, ${N_FAIL} fail"
  [[ "$N_FAIL" -eq 0 ]]
}

# ── models ─────────────────────────────────────────────────────────────────
cmd_models() {
  local free_only=0 paid_only=0 query=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --free) free_only=1 ;;
      --paid) paid_only=1 ;;
      --routers) ;; # Grizzly Auto is listed first below
      --search) shift; query="${1:-}" ;;
      -h|--help) echo "Usage: yb.sh models [--free|--paid] [--search <text>]"; return 0 ;;
      *) query="$1" ;;
    esac
    shift || true
  done
  local code
  code="$(http_get "${BASE_URL}/models" "$TMPD/models.json" 25)"
  if [[ "$code" != "200" ]]; then
    echo "Could not fetch catalog (HTTP ${code})" >&2
    return 1
  fi
  if ! have_py; then cat "$TMPD/models.json"; echo; return 0; fi
  FREE_ONLY="$free_only" PAID_ONLY="$paid_only" QUERY="$query" AUTO_MODEL="$AUTO_MODEL" \
    python3 - "$TMPD/models.json" <<'PY'
import json, os, sys
j = json.load(open(sys.argv[1]))
rows = (j.get("yieldingbear") or {}).get("data") or j.get("data") or []
free_only = os.environ.get("FREE_ONLY") == "1"
paid_only = os.environ.get("PAID_ONLY") == "1"
q = (os.environ.get("QUERY") or "").lower()
rows = sorted(rows, key=lambda m: (0 if m.get("is_free") else 1, str(m.get("id") or "")))
print("id\ttags\t$/1M in/out\tname")
if not free_only and (not q or q in "grizzly auto " + os.environ["AUTO_MODEL"]):
    print(f"{os.environ['AUTO_MODEL']}\t[auto]\trouted\tGrizzly Auto (Max or credits)")
n = 0
for m in rows:
    mid = str(m.get("id") or "?")
    is_free = m.get("is_free") is True
    if free_only and not is_free:
        continue
    if paid_only and is_free:
        continue
    name = m.get("display_name") or m.get("name") or ""
    if q and q not in mid.lower() and q not in str(name).lower():
        continue
    tags = ["free" if is_free else "paid"]
    if m.get("supports_tools"):
        tags.append("tools")
    pr = m.get("pricing") or {}
    try:
        inp = float(pr.get("input_per_mtok_usd") or 0)
        out = float(pr.get("output_per_mtok_usd") or 0)
    except Exception:
        inp = out = 0.0
    price = "0/0" if is_free else f"{inp:g}/{out:g}"
    print(f"{mid}\t[{','.join(tags)}]\t{price}\t{name}")
    n += 1
print(f"# {n} models (live catalog)", file=sys.stderr)
PY
}

# ── config writes ──────────────────────────────────────────────────────────
write_cfg() {
  # write_cfg <routing_mode> <default_model>
  resolve_paths
  local mode="$1" model="$2"
  mkdir -p "$(dirname "$CONFIG_FILE")"
  if have_py; then
    python3 - "$CONFIG_FILE" "$mode" "$model" "$BASE_URL" "$KEY_FILE" "$VERSION" <<'PY'
import json, os, sys
path, mode, model, base, keyfile, ver = sys.argv[1:7]
try:
    c = json.load(open(path))
except Exception:
    c = {"version": ver, "base_url": base, "key_file": keyfile}
c["routing_mode"] = mode
c["default_model"] = model
old = os.umask(0o077)
with open(path, "w") as f:
    json.dump(c, f, indent=2)
    f.write("\n")
os.umask(old)
PY
  else
    ( umask 077; printf '{\n  "version": "%s",\n  "base_url": "%s",\n  "routing_mode": "%s",\n  "default_model": "%s",\n  "key_file": "%s"\n}\n' \
      "$VERSION" "$BASE_URL" "$mode" "$model" "$KEY_FILE" > "$CONFIG_FILE" )
  fi
  chmod 600 "$CONFIG_FILE" 2>/dev/null || true
  if [[ -f "$ENV_FILE" ]]; then
    local tmp="$TMPD/env.sh"
    grep -v -e '^export YIELDINGBEAR_DEFAULT_MODEL=' -e '^export YIELDINGBEAR_ROUTING_MODE=' "$ENV_FILE" > "$tmp" || true
    printf 'export YIELDINGBEAR_DEFAULT_MODEL="%s"\nexport YIELDINGBEAR_ROUTING_MODE="%s"\n' "$model" "$mode" >> "$tmp"
    cat "$tmp" > "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  fi
  echo "routing_mode=${mode} default_model=${model}"
  echo "  config: ${CONFIG_FILE}"
  [[ -f "$ENV_FILE" ]] && echo "  env:    ${ENV_FILE} (source it to apply)"
  return 0
}

cmd_set_model() {
  local mid="${1:-}"
  if [[ -z "$mid" ]]; then echo "Usage: yb.sh set-model <model_id>   (pins one model; see yb.sh models)" >&2; return 2; fi
  valid_model_id "$mid" || { echo "Invalid model id: $mid" >&2; return 2; }
  if [[ "$mid" == "$AUTO_MODEL" || "$mid" == yieldingbear/grizzly-1.0g* ]]; then
    write_cfg auto "$mid"
  else
    write_cfg manual "$mid"
  fi
}

cmd_set_routing() {
  local mode="${1:-}" model="${2:-}"
  case "$mode" in
    auto)
      write_cfg auto "$AUTO_MODEL"
      echo "Grizzly Auto needs Grizzly Max or credits. Free plans: yb.sh set-routing manual"
      ;;
    manual)
      if [[ -z "$model" ]]; then model="$(lean_model)"; fi
      valid_model_id "$model" || { echo "Invalid model id: $model" >&2; return 2; }
      write_cfg manual "$model"
      ;;
    *)
      echo "Usage: yb.sh set-routing auto | manual [model_id]" >&2
      echo "  auto    Grizzly picks lean, mid or frontier per request (${AUTO_MODEL})" >&2
      echo "  manual  pin one model (default: live lean free model)" >&2
      return 2
      ;;
  esac
}

# ── agent options / decide / quote ─────────────────────────────────────────
OPT_PROMPT=""; OPT_PREFER="balanced"; OPT_MAX_USD=""; OPT_TOOLS=0; OPT_STREAM=0
OPT_MIN_TIER=""; OPT_CANDIDATES=""; OPT_MAX_TOKENS="512"; OPT_PRICING=""; OPT_JSON=0
OPT_RUN=0; OPT_MODEL=""; OPT_CHAIN=""

options_usage() {
  cat >&2 <<EOF
Usage: yb.sh $1 "<prompt>" [flags]      (prompt "-" reads stdin)
  --prefer cheapest|balanced|best   ranking (default balanced: Grizzly's pick)
  --max-usd <n>                     per-call ceiling (constraint + x-yb-max-usd on --run)
  --tools / --streaming             require tool calling / streaming
  --min-tier low|mid|high           floor the quality tier
  --candidates <id,id>              extra models to price (max 8)
  --max-tokens <n>                  output ceiling used for pricing (default 512)
  --pricing wallet|api_key          rates to price at (default: api_key if a key is set)
  --json                            raw JSON
EOF
  if [[ "$1" == "decide" ]]; then
    echo "  --run                             send the recommended request with your API key (spends)" >&2
  fi
  if [[ "$1" == "quote" ]]; then
    echo "  --model <id>  --chain <id>        model to quote (default ${AUTO_MODEL}); x402 chain" >&2
  fi
}

parse_option_args() {
  local cmd="$1"; shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --prefer) shift; OPT_PREFER="${1:-}" ;;
      --max-usd) shift; OPT_MAX_USD="${1:-}" ;;
      --tools) OPT_TOOLS=1 ;;
      --streaming) OPT_STREAM=1 ;;
      --min-tier) shift; OPT_MIN_TIER="${1:-}" ;;
      --candidates) shift; OPT_CANDIDATES="${1:-}" ;;
      --max-tokens) shift; OPT_MAX_TOKENS="${1:-}" ;;
      --pricing) shift; OPT_PRICING="${1:-}" ;;
      --json) OPT_JSON=1 ;;
      --run) OPT_RUN=1 ;;
      --model) shift; OPT_MODEL="${1:-}" ;;
      --chain) shift; OPT_CHAIN="${1:-}" ;;
      -h|--help) options_usage "$cmd"; exit 0 ;;
      -) OPT_PROMPT="$(cat)" ;;
      --*) echo "Unknown flag: $1" >&2; options_usage "$cmd"; exit 2 ;;
      *) if [[ -z "$OPT_PROMPT" ]]; then OPT_PROMPT="$1"; else OPT_PROMPT="${OPT_PROMPT} $1"; fi ;;
    esac
    shift || true
  done
  if [[ -z "$OPT_PROMPT" ]]; then options_usage "$cmd"; exit 2; fi
  case "$OPT_PREFER" in cheapest|balanced|best) ;; *) echo "--prefer must be cheapest, balanced or best" >&2; exit 2 ;; esac
  [[ "$OPT_MAX_TOKENS" =~ ^[0-9]+$ && "$OPT_MAX_TOKENS" -gt 0 ]] || { echo "--max-tokens must be a positive integer" >&2; exit 2; }
  if [[ -n "$OPT_MAX_USD" ]] && ! [[ "$OPT_MAX_USD" =~ ^[0-9]*\.?[0-9]+$ ]]; then
    echo "--max-usd must be a number like 0.01" >&2; exit 2
  fi
  case "$OPT_MIN_TIER" in ""|low|mid|high) ;; *) echo "--min-tier must be low, mid or high" >&2; exit 2 ;; esac
  if [[ -z "$OPT_PRICING" ]]; then
    load_key
    if [[ -n "$KEY" ]]; then OPT_PRICING="api_key"; else OPT_PRICING="wallet"; fi
  fi
  case "$OPT_PRICING" in wallet|api_key) ;; *) echo "--pricing must be wallet or api_key" >&2; exit 2 ;; esac
  if [[ -n "$OPT_MODEL" ]] && ! valid_model_id "$OPT_MODEL"; then echo "Invalid --model" >&2; exit 2; fi
  if [[ -n "$OPT_CHAIN" ]] && ! [[ "$OPT_CHAIN" =~ ^[A-Za-z0-9:,_-]+$ ]]; then echo "Invalid --chain" >&2; exit 2; fi
  if [[ -n "$OPT_CANDIDATES" ]] && ! [[ "$OPT_CANDIDATES" =~ ^[A-Za-z0-9._:/,\ -]+$ ]]; then
    echo "--candidates must be comma-separated model ids" >&2; exit 2
  fi
}

chat_body_json() {
  # chat_body_json [model]  → minimal chat body for the parsed prompt
  local model="${1:-}"
  local b="{"
  [[ -n "$model" ]] && b+="\"model\":\"${model}\","
  b+="\"messages\":[{\"role\":\"user\",\"content\":\"$(json_escape "$OPT_PROMPT")\"}],\"max_tokens\":${OPT_MAX_TOKENS}"
  printf '%s' "$b"
}

options_body_json() {
  local c="" ids="" id
  [[ -n "$OPT_MAX_USD" ]] && c+="\"max_usd\":${OPT_MAX_USD},"
  [[ "$OPT_TOOLS" -eq 1 ]] && c+="\"require_tools\":true,"
  [[ "$OPT_STREAM" -eq 1 ]] && c+="\"require_streaming\":true,"
  [[ -n "$OPT_MIN_TIER" ]] && c+="\"min_tier\":\"${OPT_MIN_TIER}\","
  if [[ -n "$OPT_CANDIDATES" ]]; then
    local IFS=','
    for id in $OPT_CANDIDATES; do
      id="$(printf '%s' "$id" | tr -d '[:space:]')"
      [[ -z "$id" ]] && continue
      ids+="\"${id}\","
    done
    unset IFS
    [[ -n "$ids" ]] && c+="\"candidates\":[${ids%,}],"
  fi
  printf '%s,"prefer":"%s","pricing":"%s","constraints":{%s}}' \
    "$(chat_body_json)" "$OPT_PREFER" "$OPT_PRICING" "${c%,}"
}

fetch_options() {
  local body code
  body="$(options_body_json)"
  code="$(http_post_json "${BASE_URL}/agent/options" "$body" "$TMPD/options.json" 30)"
  if [[ "$code" != "200" ]]; then
    echo "agent options HTTP ${code}" >&2
    [[ -s "$TMPD/options.json" ]] && head -c 400 "$TMPD/options.json" >&2 && echo >&2
    return 1
  fi
}

print_options() {
  if [[ "$OPT_JSON" -eq 1 ]] || ! have_py; then
    cat "$TMPD/options.json"; echo; return 0
  fi
  python3 - "$TMPD/options.json" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
prof = j.get("request_profile") or {}
cl = prof.get("classifier") or {}
print(f"pricing={j.get('pricing')} prefer={j.get('prefer')} "
      f"tokens<= {prof.get('input_tokens_max')} in / {prof.get('output_tokens_max')} out"
      + (f"  classifier={cl.get('tier')} ({cl.get('reason')})" if cl else ""))
print()
print(f"{'':2}{'option':34} {'tier':5} {'routed model':38} {'max $':>10} {'x402 $':>10}  ok")
rec = j.get("recommended")
for o in j.get("options") or []:
    mark = "*" if o.get("id") == rec else " "
    x = o.get("x402_ceiling_usd")
    xs = f"{x:.6f}" if isinstance(x, (int, float)) else "-"
    ok = "yes" if o.get("eligible") else "no: " + "; ".join(o.get("excluded_because") or [])
    src = o.get("sourced_from")
    rm = str(o.get("routed_model") or "")
    if src:
        rm += f" via {src.get('venue')}"
    print(f"{mark} {str(o.get('id'))[:34]:34} {str(o.get('tier')):5} {rm[:38]:38} {o.get('expected_max_usd', 0):>10.6f} {xs:>10}  {ok}")
print()
print(f"recommended: {rec or 'none'}  ({j.get('recommendation_reason')})")
for o in j.get("options") or []:
    if o.get("id") == rec:
        print("request patch:", json.dumps(o.get("request_patch")))
PY
}

cmd_options() {
  parse_option_args options "$@"
  fetch_options
  print_options
}

cmd_decide() {
  parse_option_args decide "$@"
  fetch_options
  have_py || { echo "decide needs python3 to merge the request patch; use yb.sh options --json" >&2; return 1; }
  local merged
  merged="$(python3 - "$TMPD/options.json" "$(chat_body_json)}" <<'PY'
import json, sys
j = json.load(open(sys.argv[1])); body = json.loads(sys.argv[2])
rec = j.get("recommended")
opt = next((o for o in j.get("options") or [] if o.get("id") == rec), None)
if not opt:
    sys.stderr.write("No option satisfies the constraints; see yb.sh options for excluded_because.\n")
    sys.exit(3)
body.update(opt.get("request_patch") or {})
sys.stderr.write(f"decision: {rec} -> {opt.get('routed_model')} (tier {opt.get('tier')}, max ${opt.get('expected_max_usd')})\n")
sys.stderr.write(f"reason:   {j.get('recommendation_reason')}\n")
print(json.dumps(body))
PY
)" || return $?
  if [[ "$OPT_RUN" -ne 1 ]]; then
    echo "$merged"
    echo "# send it: yb.sh decide \"…\" --run   (API key), or let @yieldingbear/agent-sdk pay via x402" >&2
    return 0
  fi
  load_key
  if [[ -z "$KEY" ]]; then
    echo "No API key: --run sends with an API key. Wallet agents pay per call with x402 (see yb.sh x402)." >&2
    return 2
  fi
  local extra="" code
  [[ -n "$OPT_MAX_USD" ]] && extra="x-yb-max-usd: ${OPT_MAX_USD}"
  code="$(auth_request POST "${BASE_URL}/chat/completions" "$TMPD/run.json" 120 "$merged" "$TMPD/run.hdr" "$extra")"
  echo "HTTP ${code}"
  grep -i -E '^(x-cost-usd|x-balance-usd|x-yb-routing-tier|x-yb-routing-target|x-yb-budget-downgraded):' "$TMPD/run.hdr" 2>/dev/null | tr -d '\r' | sed 's/^/  /' || true
  python3 - "$TMPD/run.json" <<'PY' 2>/dev/null || head -c 600 "$TMPD/run.json"
import json, sys
j = json.load(open(sys.argv[1]))
if j.get("error"):
    print("error:", j["error"].get("message") if isinstance(j["error"], dict) else j["error"])
else:
    c = (j.get("choices") or [{}])[0]
    t = (c.get("message") or {}).get("content") or ""
    print("model:", j.get("model"))
    print(t.strip())
PY
  [[ "$code" == "200" || "$code" == "201" ]]
}

cmd_quote() {
  parse_option_args quote "$@"
  local body code url="${BASE_URL}/x402/quote"
  body="$(chat_body_json "${OPT_MODEL:-$AUTO_MODEL}")}"
  [[ -n "$OPT_CHAIN" ]] && url="${url}?chain=${OPT_CHAIN}"
  code="$(http_post_json "$url" "$body" "$TMPD/quote.json" 30)"
  if [[ "$code" != "200" ]]; then
    echo "quote HTTP ${code}" >&2
    head -c 400 "$TMPD/quote.json" >&2 2>/dev/null || true; echo >&2
    return 1
  fi
  if [[ "$OPT_JSON" -eq 1 ]] || ! have_py; then cat "$TMPD/quote.json"; echo; return 0; fi
  python3 - "$TMPD/quote.json" <<'PY'
import json, sys
j = json.load(open(sys.argv[1])); q = j.get("quote") or {}; p = q.get("pricing") or {}
print(f"model:    {q.get('requested_model')} -> {q.get('priced_model')} (tier {q.get('routing_tier')})")
print(f"x402 pay: ${q.get('amount_usd')}  = ${q.get('credited_usd')} usage ceiling + ${q.get('platform_fee_usd')} fee ($0.001 or {(q.get('platform_fee_bps') or 0) / 100:g}%, whichever is larger)")
if p:
    print(f"rates:    {p.get('basis')} {p.get('kind')} x{p.get('list_multiplier')} list "
          f"(${q.get('input_usd_per_mtok')}/${q.get('output_usd_per_mtok')} per 1M)")
print("settled before the model runs; unused ceiling stays as wallet credit; if the call fails the payment stays as credit and the fee is refunded")
x = j.get("x402") or {}
if x.get("enabled"):
    print("x402:     enabled", ", ".join(str(c) for c in (x.get("chains") or [])))
else:
    print("x402:     not enabled yet, use an API key (this quote shows what a wallet agent would pay)")
PY
}

# ── x402 / chains ──────────────────────────────────────────────────────────
cmd_x402() {
  local code
  code="$(http_get "${BASE_URL}/chains" "$TMPD/chains.json" 20)"
  if [[ "$code" != "200" ]]; then echo "GET /api/v1/chains HTTP ${code}" >&2; return 1; fi
  if [[ "${1:-}" == "--json" ]] || ! have_py; then cat "$TMPD/chains.json"; echo; return 0; fi
  python3 - "$TMPD/chains.json" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
chains = j.get("chains") or []
on = [c for c in chains if c.get("x402") is True]
wa = j.get("wallet_auth") or {}
x = j.get("x402") or {}
print(f"default chain:  {j.get('default_chain') or 'none'}")
if on:
    print("x402 USDC pay-per-call: enabled on " + ", ".join(c.get("chain") for c in on))
    print(f"  per request ${x.get('min_usd')} to ${x.get('max_usd')}; settled before the answer; a failed call keeps the payment as credit, fee refunded")
else:
    print("x402 USDC pay-per-call: not enabled yet, use an API key (yb.sh install)")
print(f"wallet sign-in (SIWE): {'available' if wa.get('enabled') else 'not available'}")
print()
print(f"{'chain':14} {'x402':5} {'deposits':8} {'sign-in':7}  network")
for c in chains:
    yn = lambda v: "yes" if v else "no"
    print(f"{str(c.get('chain')):14} {yn(c.get('x402')):5} {yn(c.get('deposits')):8} {yn(c.get('wallet_sign_in')):7}  {c.get('network')}{' (testnet)' if c.get('testnet') else ''}")
print()
print("Wallet agents: @yieldingbear/agent-sdk handles x402 (EIP-3009), SIWE and budgets.")
print("Manifest: " + str(j.get("agent") or "/api/v1/agent"))
PY
}

# ── explain / smoke / install ──────────────────────────────────────────────
cmd_explain() {
  cat <<EOF
Yielding Bear: One API for 100+ models, plus an agent SDK.

Grizzly Auto  (model ${AUTO_MODEL})
  Grizzly reads each request and fits lean, mid or frontier to it, with live
  per-token prices. Needs Grizzly Max (\$99/mo) or credits.
  Pin a tier:   body.routing.tier = low|mid|high   (or header x-yb-routing-tier)
  Force model:  body.routing.force = <model id>    (or header x-yb-routing-force)
Pinned models
  Any catalog id (yb.sh models). Free plan: lean free models only.
Decide before spending
  yb.sh options "<prompt>"  ranks Grizzly's pick, each tier and candidates by
  worst-case cost, tier and tool support (POST /api/v1/agent/options, free, no key).
  yb.sh decide "<prompt>" [--run]  merges the recommended request patch.
Budgets
  x-yb-max-usd caps a call; x-yb-budget-policy: downgrade (default) | reject.
Pay
  API key: Free (5 RPM) · credits (20 RPM, \$10 min, never expire) · Grizzly Max (\$99/mo, 60 RPM).
  Wallet agents: x402 USDC per call, or SIWE wallet sessions. Rates: list price for a
  pinned model; Grizzly Auto adds 20% of its savings vs Sonnet 4.6. Fee: \$0.001 or 5.5%
  per x402 payment (whichever is larger), 5% per deposit. A failed call keeps the
  payment as credit and refunds the fee. Check: yb.sh x402
EOF
  local code
  code="$(http_get "${SITE_URL}/api/health/grizzly-routing" "$TMPD/explain.json" 12)"
  if [[ "$code" == "200" ]] && have_py; then
    echo ""
    echo "Live Grizzly tiers:"
    python3 - "$TMPD/explain.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1])); t = j.get("tiers") or {}
for k, label in (("high", "frontier"), ("mid", "mid"), ("low", "lean")):
    x = t.get(k) or {}
    if x.get("model"):
        price = "free" if x.get("is_free") else f"${x.get('input_per_mtok_usd')}/${x.get('output_per_mtok_usd')} per 1M"
        print(f"  {label:8} {x.get('model')}  ({price})")
PY
  fi
}

cmd_smoke() {
  load_key
  if [[ -z "$KEY" ]]; then
    echo "No API key. Run: yb.sh install  (or set YIELDINGBEAR_API_KEY)" >&2
    return 2
  fi
  local model="${1:-}" code
  [[ -z "$model" ]] && model="$(cfg_get default_model || true)"
  [[ -z "$model" ]] && model="$(lean_model)"
  valid_model_id "$model" || { echo "Invalid model id: $model" >&2; return 2; }
  code="$(auth_request POST "${BASE_URL}/chat/completions" "$TMPD/smoke.json" 90 \
    "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly: ready\"}],\"max_tokens\":32}")"
  echo "HTTP ${code} model=${model}"
  if have_py && [[ -s "$TMPD/smoke.json" ]]; then
    python3 - "$TMPD/smoke.json" <<'PY' 2>/dev/null || true
import json, sys
j = json.load(open(sys.argv[1]))
if j.get("error"):
    e = j["error"]
    print("error:", e.get("message") if isinstance(e, dict) else e)
else:
    c = (j.get("choices") or [{}])[0]
    print("reply:", ((c.get("message") or {}).get("content") or "").strip()[:120])
PY
  fi
  [[ "$code" == "200" || "$code" == "201" ]]
}

cmd_install() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "${dir}/install.sh" ]]; then
    exec bash "${dir}/install.sh" "$@"
  fi
  echo "install.sh not found next to yb.sh. Run: curl -fsSL ${SITE_URL}/install.sh | bash" >&2
  return 1
}

usage() {
  cat <<EOF
yb.sh v${VERSION}  Yielding Bear skill CLI  (${SITE_URL})

Setup
  yb.sh install [--yes]          Key, plan, routing, Hermes/OpenClaw wiring
  yb.sh status                   Paths, key (prefix only), routing, model
  yb.sh doctor [--no-chat]       Key, catalog, routing health, options, x402
Models + routing
  yb.sh models [--free|--paid] [--search <text>]
  yb.sh set-routing auto|manual [model]   Grizzly Auto or a pinned model
  yb.sh set-model <id>           Pin one model
  yb.sh explain | why            How routing, budgets and payment work
  yb.sh smoke [model]            One tiny chat call with your key
Agentic inference
  yb.sh options "<prompt>" [--prefer cheapest|balanced|best] [--max-usd N]
                [--tools] [--min-tier low|mid|high] [--candidates a,b] [--json]
  yb.sh decide "<prompt>" [same flags] [--run]
Wallet pay-per-call
  yb.sh x402 [--json]            Chains, x402 + wallet sign-in status
  yb.sh quote "<prompt>" [--model id] [--chain base]   x402 price for a call
EOF
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    install) cmd_install "$@" ;;
    status) cmd_status "$@" ;;
    doctor) cmd_doctor "$@" ;;
    models) cmd_models "$@" ;;
    set-routing|set_routing|routing) cmd_set_routing "$@" ;;
    set-model|set_model) cmd_set_model "$@" ;;
    options) cmd_options "$@" ;;
    decide) cmd_decide "$@" ;;
    quote) cmd_quote "$@" ;;
    x402|chains) cmd_x402 "$@" ;;
    explain|why) cmd_explain "$@" ;;
    smoke) cmd_smoke "$@" ;;
    version|--version|-v) echo "yb.sh v${VERSION}" ;;
    -h|--help|help|"") usage ;;
    *) echo "Unknown command: $cmd" >&2; usage >&2; return 2 ;;
  esac
}

main "$@"
