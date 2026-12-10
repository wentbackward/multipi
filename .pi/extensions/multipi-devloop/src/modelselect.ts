/**
 * Model selection for a role child (spec 2026-12-09 §1.6, §1.7). Pure node: the registry
 * list and the probe are injected by `tools.ts` (the only side that sees pi).
 */

/** The slice of a pi registry model the selection reads. */
export interface RegistryModel {
	provider: string;
	id: string;
	/** Input kinds the model accepts (`"text"`, `"image"`). */
	input: readonly string[];
}

export interface ModelChoice {
	/** The `--model` value; undefined = no flag (the settings default). */
	model?: string;
	/** True when an `inputs: image` role runs on a model that cannot see (the graceful fallback). */
	textMode: boolean;
}

/** At most this many OTHER image models are probed before the text-mode fallback, so a
 * registry of unreachable models cannot hold a dispatch for long (each probe is bounded). */
export const MAX_IMAGE_PROBES = 5;

/** The marker the record, the status and the board show for a text-mode run. */
export const TEXT_MODE_MARK = "text mode — no vision model";

const acceptsImage = (m: RegistryModel): boolean => m.input.includes("image");
const modelArg = (m: RegistryModel): string => `${m.provider}/${m.id}`;

/** Find a `--model` value (`provider/id`, or a bare id) in the registry. */
export function findInRegistry(registry: readonly RegistryModel[], model: string): RegistryModel | undefined {
	return registry.find((m) => modelArg(m) === model) ?? registry.find((m) => m.id === model);
}

/** Precedence of spec §1.6: config `roles.<name>.model` > role frontmatter > parent session. */
export function resolveRoleModel(configModel: string | undefined, roleModel: string | undefined, parentModel: string | undefined): string | undefined {
	return configModel || roleModel || parentModel || undefined;
}

/**
 * Select, probe, fall back (spec §1.7). A role that does not want images keeps its resolved
 * model untouched. For `inputs: image`:
 *  1. the resolved model, when the registry says it accepts images and it answers the probe;
 *  2. else the first registry model that accepts images and answers the probe (registry
 *     order, at most MAX_IMAGE_PROBES tried);
 *  3. else the resolved model in TEXT MODE.
 */
export async function selectRoleModel(o: {
	resolved: string | undefined;
	wantsImage: boolean;
	registry: readonly RegistryModel[];
	probe: (model: string) => Promise<boolean>;
}): Promise<ModelChoice> {
	if (!o.wantsImage) return { model: o.resolved, textMode: false };
	const own = o.resolved ? findInRegistry(o.registry, o.resolved) : undefined;
	if (own && acceptsImage(own) && (await o.probe(o.resolved!))) return { model: o.resolved, textMode: false };
	let tried = 0;
	for (const m of o.registry) {
		if (m === own || !acceptsImage(m)) continue;
		if (tried >= MAX_IMAGE_PROBES) break;
		tried += 1;
		if (await o.probe(modelArg(m))) return { model: modelArg(m), textMode: false };
	}
	return { model: o.resolved, textMode: true };
}
