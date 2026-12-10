import assert from "node:assert/strict";
import test from "node:test";
import { MAX_IMAGE_PROBES, findInRegistry, resolveRoleModel, selectRoleModel, type RegistryModel } from "../../extension/src/modelselect.ts";

const text = (id: string): RegistryModel => ({ provider: "local", id, input: ["text"] });
const vision = (id: string): RegistryModel => ({ provider: "local", id, input: ["text", "image"] });

/** A probe that answers for the listed models and records every call. */
function probe(ok: string[]) {
	const calls: string[] = [];
	return { calls, fn: async (m: string) => (calls.push(m), ok.includes(m)) };
}

test("resolveRoleModel: config > frontmatter > parent; nothing set is undefined", () => {
	assert.equal(resolveRoleModel("c/m", "f/m", "p/m"), "c/m");
	assert.equal(resolveRoleModel(undefined, "f/m", "p/m"), "f/m");
	assert.equal(resolveRoleModel(undefined, undefined, "p/m"), "p/m");
	assert.equal(resolveRoleModel(undefined, undefined, undefined), undefined);
});

test("findInRegistry matches provider/id, then a bare id", () => {
	const reg = [text("a"), vision("b")];
	assert.equal(findInRegistry(reg, "local/b"), reg[1]);
	assert.equal(findInRegistry(reg, "a"), reg[0]);
	assert.equal(findInRegistry(reg, "other/a"), undefined, "another provider's model of the same id is not a match");
	assert.equal(findInRegistry(reg, "nope"), undefined);
});

test("a role that does not want images keeps its resolved model and is never probed", async () => {
	const p = probe([]);
	assert.deepEqual(await selectRoleModel({ resolved: "local/a", wantsImage: false, registry: [text("a")], probe: p.fn }), { model: "local/a", textMode: false });
	assert.deepEqual(p.calls, []);
});

test("inputs: image — the resolved model is used when it accepts images and answers the probe", async () => {
	const p = probe(["local/v"]);
	assert.deepEqual(await selectRoleModel({ resolved: "local/v", wantsImage: true, registry: [vision("w"), vision("v")], probe: p.fn }), { model: "local/v", textMode: false });
	assert.deepEqual(p.calls, ["local/v"]);
});

test("inputs: image — a resolved model without image input yields the first registry vision model that answers", async () => {
	const p = probe(["local/v2"]);
	const got = await selectRoleModel({ resolved: "local/t", wantsImage: true, registry: [text("t"), vision("v1"), vision("v2")], probe: p.fn });
	assert.deepEqual(got, { model: "local/v2", textMode: false });
	assert.deepEqual(p.calls, ["local/v1", "local/v2"], "a candidate that fails the probe is skipped; the text model is never probed");
});

test("inputs: image — no vision model answers: the resolved model runs in text mode", async () => {
	assert.deepEqual(await selectRoleModel({ resolved: "local/t", wantsImage: true, registry: [text("t")], probe: probe([]).fn }), { model: "local/t", textMode: true });
	assert.deepEqual(await selectRoleModel({ resolved: undefined, wantsImage: true, registry: [], probe: probe([]).fn }), { model: undefined, textMode: true });
	// The resolved model accepts images but does not answer, and nothing else does either.
	assert.deepEqual(await selectRoleModel({ resolved: "local/v", wantsImage: true, registry: [vision("v")], probe: probe([]).fn }), { model: "local/v", textMode: true });
});

test("inputs: image — the number of other models probed is bounded", async () => {
	const p = probe([]);
	const registry = Array.from({ length: MAX_IMAGE_PROBES + 4 }, (_, i) => vision(`v${i}`));
	const got = await selectRoleModel({ resolved: "local/t", wantsImage: true, registry, probe: p.fn });
	assert.equal(got.textMode, true);
	assert.equal(p.calls.length, MAX_IMAGE_PROBES);
});
