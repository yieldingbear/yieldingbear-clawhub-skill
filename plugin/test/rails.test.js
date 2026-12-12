import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  AUTO_ROUTER,
  LEAN_DEFAULT,
  autoAccess,
  canonicalModelId,
  isYbSafeModelId,
  modelAllowed,
  parseCatalog,
  pickFromOptions,
  resolveLean,
  selectModelOverride,
  stripEnvelope,
} from "../lib/rails.js";

const catalog = parseCatalog({
  object: "list",
  data: [{ id: "x" }],
  yieldingbear: {
    data: [
      { id: "liquid/lfm-3-1.7b", is_free: true },
      { id: "nvidia/nemotron-3.5-lightning", is_free: true },
      { id: "google/gemini-2.5-flash", is_free: false },
      { id: "anthropic/claude-sonnet-5", is_free: false },
      { id: "old/model", is_free: false, deprecated: true },
    ],
  },
});

describe("ids", () => {
  it("public Auto id is grizzly-max and legacy ids map to it", () => {
    assert.equal(AUTO_ROUTER, "yieldingbear/grizzly-max");
    assert.equal(canonicalModelId("yieldingbear/grizzly-1.0g-pro"), AUTO_ROUTER);
    assert.equal(canonicalModelId("google/gemini-2.5-flash"), "google/gemini-2.5-flash");
  });
  it("rejects bare frontier ids", () => {
    assert.equal(isYbSafeModelId("claude-opus-4"), false);
    assert.equal(isYbSafeModelId("gpt-4o"), false);
    assert.equal(isYbSafeModelId("anthropic/claude-sonnet-5"), true);
  });
  it("parses the yieldingbear catalog block and skips deprecated rows", () => {
    assert.equal(catalog.ids.has("old/model"), false);
    assert.equal(catalog.free.has("nvidia/nemotron-3.5-lightning"), true);
    assert.equal(catalog.firstFree, "liquid/lfm-3-1.7b");
  });
});

describe("stripEnvelope", () => {
  it("strips slack-ish mention and finds skill", () => {
    assert.equal(stripEnvelope("<@U123> Skill: github please review").skillHint, "github");
  });
  it("finds slash skill", () => {
    assert.equal(stripEnvelope("/summarize this thread").skillHint, "summarize");
  });
});

describe("autoAccess", () => {
  it("uses the live plan first", () => {
    assert.equal(autoAccess("free", "pro", "auto").autoAllowed, false);
    assert.equal(autoAccess("payg", null, "manual").autoAllowed, true);
    assert.equal(autoAccess("pro", null, null).autoAllowed, true);
  });
  it("falls back to the installer plan, then the routing choice", () => {
    assert.equal(autoAccess(null, "free", "auto").autoAllowed, false);
    assert.equal(autoAccess(null, "unknown", "auto").autoAllowed, true);
    assert.equal(autoAccess(null, null, null).autoAllowed, false);
  });
});

describe("resolveLean", () => {
  it("keeps the default when it is live and free", () => {
    assert.equal(resolveLean(undefined, catalog), LEAN_DEFAULT);
  });
  it("replaces a lean model that left the catalog", () => {
    assert.equal(resolveLean("liquid/lfm-2.5-2.6b", catalog), LEAN_DEFAULT);
    const noLightning = parseCatalog({ data: [{ id: "liquid/lfm-3-1.7b", is_free: true }] });
    assert.equal(resolveLean(undefined, noLightning), "liquid/lfm-3-1.7b");
  });
});

describe("modelAllowed", () => {
  it("only allows catalog ids, and paid ids only with Auto access", () => {
    assert.equal(modelAllowed("anthropic/claude-sonnet-4.6", { autoAllowed: true, catalog }), false);
    assert.equal(modelAllowed("google/gemini-2.5-flash", { autoAllowed: true, catalog }), true);
    assert.equal(modelAllowed("google/gemini-2.5-flash", { autoAllowed: false, catalog }), false);
    assert.equal(modelAllowed("liquid/lfm-3-1.7b", { autoAllowed: false, catalog }), true);
    assert.equal(modelAllowed(AUTO_ROUTER, { autoAllowed: false, catalog }), false);
  });
});

describe("selectModelOverride", () => {
  it("Grizzly Auto for paid accounts, with a lean fallback", () => {
    const d = selectModelOverride({ prompt: "hello", liveTier: "pro", catalog });
    assert.equal(d.modelOverride, AUTO_ROUTER);
    assert.deepEqual(d.fallbacks, [LEAN_DEFAULT]);
  });

  it("never forces Auto on a Free account, even if the installer chose auto", () => {
    const d = selectModelOverride({
      prompt: "hello",
      installConfig: { routing_mode: "auto", default_model: AUTO_ROUTER },
      liveTier: "free",
      catalog,
    });
    assert.equal(d.modelOverride, LEAN_DEFAULT);
    assert.deepEqual(d.fallbacks, []);
  });

  it("respects the installer's manual pin", () => {
    const d = selectModelOverride({
      installConfig: { routing_mode: "manual", default_model: "liquid/lfm-3-1.7b", plan_tier: "free" },
      catalog,
    });
    assert.equal(d.modelOverride, "liquid/lfm-3-1.7b");
    assert.equal(d.reason, "manual_pin");
  });

  it("drops a pin that is no longer in the catalog", () => {
    const d = selectModelOverride({
      installConfig: { routing_mode: "manual", default_model: "anthropic/claude-sonnet-4.6" },
      liveTier: "pro",
      catalog,
    });
    assert.equal(d.modelOverride, AUTO_ROUTER);
    assert.match(d.reason, /manual_pin_unavailable/);
  });

  it("reads grizzly-ops.json for back-compat and maps the legacy Auto id", () => {
    const d = selectModelOverride({
      opsConfig: { routing_mode: "manual", default_model: "yieldingbear/grizzly-1.0g-pro" },
      liveTier: "payg",
      catalog,
    });
    assert.equal(d.modelOverride, AUTO_ROUTER);
  });

  it("installer config wins over grizzly-ops.json", () => {
    const d = selectModelOverride({
      installConfig: { routing_mode: "manual", default_model: "google/gemini-2.5-flash" },
      opsConfig: { routing_mode: "auto" },
      liveTier: "pro",
      catalog,
    });
    assert.equal(d.modelOverride, "google/gemini-2.5-flash");
    assert.deepEqual(d.fallbacks, [LEAN_DEFAULT]);
  });

  it("unknown plan and no config: lean, not Auto", () => {
    const d = selectModelOverride({ prompt: "hi", catalog });
    assert.equal(d.modelOverride, LEAN_DEFAULT);
  });

  it("has no built-in skill map: Grizzly Auto picks unless the user configured a rail", () => {
    const d = selectModelOverride({ prompt: "Skill: github review", liveTier: "pro", catalog });
    assert.equal(d.modelOverride, AUTO_ROUTER);
  });

  it("uses the options pick for a configured rail when it is in the catalog", () => {
    const d = selectModelOverride({
      prompt: "Skill: github review",
      opsConfig: { skill_rails: { github: "high" } },
      liveTier: "pro",
      catalog,
      railPick: "anthropic/claude-sonnet-5",
    });
    assert.equal(d.modelOverride, "anthropic/claude-sonnet-5");
    assert.equal(d.rail, "high");
  });

  it("ignores an options pick that is not in the catalog", () => {
    const d = selectModelOverride({
      prompt: "Skill: github",
      opsConfig: { skill_rails: { github: "high" } },
      liveTier: "pro",
      catalog,
      railPick: "anthropic/claude-sonnet-4.6",
    });
    assert.equal(d.modelOverride, AUTO_ROUTER);
  });

  it("free rail and force-free go to the lean model", () => {
    assert.equal(
      selectModelOverride({ prompt: "/summarize", opsConfig: { vk_bindings: { summarize: "free" } }, liveTier: "pro", catalog }).modelOverride,
      LEAN_DEFAULT,
    );
    assert.equal(selectModelOverride({ prompt: "x", liveTier: "pro", catalog, forceFree: true }).modelOverride, LEAN_DEFAULT);
  });

  it("never returns a bare provider-less id", () => {
    const d = selectModelOverride({
      installConfig: { routing_mode: "manual", default_model: "claude-opus-4" },
      liveTier: "pro",
      catalog,
    });
    assert.equal(d.modelOverride, AUTO_ROUTER);
  });
});

describe("pickFromOptions", () => {
  const options = {
    recommended: "grizzly:high",
    options: [
      { id: "grizzly:auto", eligible: true, routed_model: "google/gemini-2.5-flash", request_patch: { model: AUTO_ROUTER } },
      { id: "grizzly:high", eligible: true, routed_model: "anthropic/claude-sonnet-5", request_patch: { model: AUTO_ROUTER, routing: { tier: "high" } } },
      { id: "market:venice:x", eligible: true, routed_model: "market/venice/x", request_patch: { model: "market/venice/x" } },
      { id: "model:z", eligible: false, routed_model: "liquid/lfm-3-1.7b", request_patch: { model: "liquid/lfm-3-1.7b" } },
    ],
  };
  it("resolves a Grizzly tier option to its catalog model", () => {
    assert.equal(pickFromOptions(options, { autoAllowed: true, catalog }), "anthropic/claude-sonnet-5");
  });
  it("skips options a Free account cannot use and ineligible options", () => {
    assert.equal(pickFromOptions(options, { autoAllowed: false, catalog }), null);
  });
  it("maps the auto option to Grizzly Auto", () => {
    assert.equal(pickFromOptions({ ...options, recommended: "grizzly:auto" }, { autoAllowed: true, catalog }), AUTO_ROUTER);
  });
});
