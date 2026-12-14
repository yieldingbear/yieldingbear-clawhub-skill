/**
 * Pure model selection for the Yielding Bear OpenClaw plugin (no network, no fs).
 *
 * Rules:
 *  - Grizzly Auto (yieldingbear/grizzly-max) only for accounts that can use it
 *    (credits, Grizzly Max, Team, Enterprise). Free accounts get a free model.
 *  - Respect the installer's routing choice (yieldingbear.json); grizzly-ops.json
 *    is read for back-compat.
 *  - Only override to the Auto id or to ids present in the live catalog.
 *  - Never return a bare provider-less id (claude-*, gpt-*, o1…).
 */

/** Public Grizzly Auto id. */
export const AUTO_ROUTER = "yieldingbear/grizzly-max";
/** Legacy internal ids that mean Grizzly Auto. */
export const LEGACY_AUTO_IDS = ["yieldingbear/grizzly-1.0g-pro"];
/** Lean free default (Grizzly low tier). Replaced by a live free id when missing from the catalog. */
export const LEAN_DEFAULT = "nvidia/nemotron-3.5-lightning";
/** Plans that include Grizzly Auto and paid models. */
// "wallet": wallet mode, where prepaid wallet credit pays for Auto.
export const AUTO_PLANS = ["payg", "pro", "team", "enterprise", "wallet"];

/**
 * Strip Slack/Telegram/CLI envelopes and find a skill hint if present.
 * @returns {{ cleaned: string, skillHint: string | null }}
 */
export function stripEnvelope(prompt) {
  if (!prompt || typeof prompt !== "string") return { cleaned: "", skillHint: null };
  let s = prompt;
  s = s.replace(/^\[.*?\]\s*/g, "");
  s = s.replace(/^<@[A-Z0-9]+>\s*/gi, "");
  s = s.replace(/^@\w+\s+/g, "");
  const m =
    s.match(/(?:skill|using skill)\s*[:=]?\s*[`"']?([a-z0-9][\w.-]{1,64})/i) ||
    s.match(/^\/([a-z][\w-]{1,64})\b/i);
  return { cleaned: s.trim(), skillHint: m ? m[1].toLowerCase() : null };
}

export function normalizeRail(rail) {
  if (!rail) return null;
  const r = String(rail).toLowerCase();
  if (r === "low" || r === "lean") return "free";
  if (r === "high" || r === "mid" || r === "free") return r;
  return null;
}

/** Map legacy Grizzly ids to the public Auto id. */
export function canonicalModelId(id) {
  if (!id || typeof id !== "string") return null;
  const s = id.trim();
  if (!s) return null;
  if (LEGACY_AUTO_IDS.includes(s) || s.startsWith("yieldingbear/grizzly-1.0g")) return AUTO_ROUTER;
  return s;
}

/** Reject bare frontier names without a provider prefix. */
export function isYbSafeModelId(id) {
  if (!id || typeof id !== "string") return false;
  const s = id.trim();
  if (!s) return false;
  if (/^claude-/i.test(s) || /^gpt-/i.test(s) || /^o[0-9]/i.test(s)) return false;
  if (!s.includes("/")) return false;
  return /^[A-Za-z0-9._:/-]{3,200}$/.test(s);
}

/**
 * Parse GET /api/v1/models into id sets.
 * @returns {{ ids: Set<string>, free: Set<string>, firstFree: string | null }}
 */
export function parseCatalog(json) {
  const rows = (json && ((json.yieldingbear && json.yieldingbear.data) || json.data)) || [];
  const ids = new Set();
  const free = new Set();
  let firstFree = null;
  for (const m of Array.isArray(rows) ? rows : []) {
    if (!m || typeof m.id !== "string") continue;
    if (m.deprecated === true || m.is_active === false) continue;
    ids.add(m.id);
    if (m.is_free === true) {
      free.add(m.id);
      if (!firstFree) firstFree = m.id;
    }
  }
  return { ids, free, firstFree };
}

/**
 * Can this account use Grizzly Auto / paid models?
 * @param {string|null} liveTier tier from GET /api/v1/plan (null = unknown)
 * @param {string|null} configTier plan_tier written by the installer
 * @param {string|null} routingMode installer / ops routing mode
 * @returns {{ autoAllowed: boolean, basis: string }}
 */
export function autoAccess(liveTier, configTier, routingMode) {
  const tier = liveTier || (configTier && configTier !== "unknown" ? configTier : null);
  if (tier) {
    return { autoAllowed: AUTO_PLANS.includes(String(tier).toLowerCase()), basis: liveTier ? "plan" : "config_plan" };
  }
  // Unknown plan: only use Auto when the operator chose it at install time.
  return { autoAllowed: routingMode === "auto", basis: "routing_mode" };
}

/** Pick the lean free model: configured → default → first live free id. */
export function resolveLean(configured, catalog) {
  const want = canonicalModelId(configured) || LEAN_DEFAULT;
  if (!catalog) return want;
  if (catalog.free.has(want)) return want;
  if (catalog.free.has(LEAN_DEFAULT)) return LEAN_DEFAULT;
  return catalog.firstFree || want;
}

/**
 * Is `id` a model this account can be routed to?
 * Auto needs autoAllowed. Catalog ids must be listed live (when the catalog is known)
 * and free unless autoAllowed.
 */
export function modelAllowed(id, { autoAllowed, catalog }) {
  const m = canonicalModelId(id);
  if (!m || !isYbSafeModelId(m)) return false;
  if (m === AUTO_ROUTER) return autoAllowed;
  if (!catalog) return autoAllowed; // catalog unreachable: only trust pins on paid accounts
  if (!catalog.ids.has(m)) return false;
  return autoAllowed || catalog.free.has(m);
}

/**
 * Choose the model for one OpenClaw turn.
 *
 * @param {object} o
 * @param {string} [o.prompt]
 * @param {object} [o.installConfig]   yieldingbear.json from install.sh
 * @param {object} [o.opsConfig]       grizzly-ops.json (back-compat: routing_mode, default_model, skill_rails, vk_bindings)
 * @param {string|null} [o.liveTier]   tier from GET /api/v1/plan
 * @param {object|null} [o.catalog]    parseCatalog() result, null when unreachable
 * @param {boolean} [o.forceFree]      daily cap / burn-down tripped
 * @param {string|null} [o.railPick]   model chosen by POST /api/v1/agent/options for the rail (index.js)
 * @param {string} [o.leanModel]       plugin config override
 * @returns {{ modelOverride: string, rail: string, reason: string, skill: string|null,
 *            autoAllowed: boolean, lean: string, fallbacks: string[] }}
 */
export function selectModelOverride(o = {}) {
  const install = o.installConfig || {};
  const ops = o.opsConfig || {};
  const catalog = o.catalog || null;
  const { skillHint } = stripEnvelope(o.prompt || "");

  const routingMode = install.routing_mode || ops.routing_mode || null;
  const pinned = canonicalModelId(install.default_model || ops.default_model || null);
  const { autoAllowed, basis } = autoAccess(o.liveTier || null, install.plan_tier || null, routingMode);
  const lean = resolveLean(o.leanModel || install.lean_model, catalog);
  const ctx = { autoAllowed, catalog };

  const done = (modelOverride, rail, reason) => ({
    modelOverride,
    rail,
    reason,
    skill: skillHint,
    autoAllowed,
    lean,
    // On a 402 (or any failure) from a non-lean pick, fall back to the lean free model.
    fallbacks: modelOverride === lean ? [] : [lean],
  });
  const leanOrAuto = (why) =>
    autoAllowed ? done(AUTO_ROUTER, "auto", why) : done(lean, "free", `${why}+lean(${basis})`);

  if (o.forceFree) return done(lean, "free", "daily_or_burn_force_free");

  // User-configured rails only (no built-in skill map: Grizzly Auto picks by default).
  const vk = ops.vk_bindings || {};
  const skillRails = ops.skill_rails || {};
  let rail = null;
  let railWhy = null;
  if (skillHint && vk[skillHint]) {
    rail = normalizeRail(vk[skillHint]);
    railWhy = `vk_bind:${skillHint}`;
  } else if (skillHint && skillRails[skillHint]) {
    rail = normalizeRail(skillRails[skillHint]);
    railWhy = `skill_rail:${skillHint}`;
  }
  if (rail === "free") return done(lean, "free", railWhy);
  if (rail === "high" || rail === "mid") {
    if (o.railPick && modelAllowed(o.railPick, ctx)) return done(canonicalModelId(o.railPick), rail, `${railWhy}+options`);
    return leanOrAuto(`${railWhy}+no_option`);
  }

  if (routingMode === "manual" && pinned) {
    if (modelAllowed(pinned, ctx)) return done(pinned, pinned === AUTO_ROUTER ? "auto" : "pinned", "manual_pin");
    return leanOrAuto("manual_pin_unavailable");
  }
  // Older configs with a concrete default_model and no routing_mode.
  if (!routingMode && pinned && pinned !== AUTO_ROUTER && modelAllowed(pinned, ctx)) {
    return done(pinned, "pinned", "default_model");
  }
  return leanOrAuto(autoAllowed ? "auto" : "auto_not_available");
}

/**
 * Turn POST /api/v1/agent/options into a concrete catalog model for a rail.
 * Grizzly tier options resolve to their routed_model (a catalog id) because a
 * model-resolve hook cannot send body.routing.
 */
export function pickFromOptions(json, { autoAllowed, catalog }) {
  const opts = (json && Array.isArray(json.options) ? json.options : []).filter((x) => x && x.eligible);
  const usable = opts
    .map((x) => {
      const patchModel = x.request_patch && x.request_patch.model;
      const tierPinned = x.request_patch && x.request_patch.routing;
      const id = canonicalModelId(tierPinned || !patchModel ? x.routed_model : patchModel);
      return { id, rec: x.id === json.recommended };
    })
    .filter((x) => x.id && !String(x.id).startsWith("market/") && modelAllowed(x.id, { autoAllowed, catalog }));
  const rec = usable.find((x) => x.rec);
  return (rec || usable[0] || {}).id || null;
}
