SHELL := /bin/bash

# The check legs are serial by design (ticket #320). Under `make -j`, the ts leg
# could start before the install guard finishes npm ci and die with "tsc: not
# found". .NOTPARALLEL keeps the legs ordered even if someone parallelizes.
.NOTPARALLEL:

# The install guard (ticket #312): a fresh clone has no node_modules. Without the guard,
# `make check` would die with "tsc: not found" until someone runs npm ci by hand. The
# guard runs npm ci only when the directory is absent; every later run prints one line
# and moves on.
install:
	@if [ -d node_modules ]; then \
		echo "install: node_modules present — nothing to do"; \
	else \
		echo "install: node_modules absent — running npm ci"; \
		npm ci --no-audit --no-fund; \
	fi

check: install ts shellcheck smoke hygiene

ts:
	npm run check

# Run from scripts/ so the `$scripts_dir/lib/common.sh` dot-sources resolve to the
# input file and are followed (shellcheck 0.11.0 resolves them CWD-relative).
# The suite-side files (smoke.sh's wrapper, smoke-lib.sh, smoke-runner.sh, the parts)
# run at --severity=warning. Their info-level notes are the suite's deliberate
# `&& pass || fail` idiom — inherited verbatim from the monolith, where the count was
# 823 (610 at top level). A per-statement directive is not feasible; a file-level
# disable of THAT idiom is forbidden. The rest of the tree keeps the default
# strictness. Triage policy: docs/DECISIONS.md, ticket #236; the split: #308.
# The parts carry one narrower file-level disable (SC2154): $plugin/$work/$smoke_real_git
# are assigned by smoke_part_init in smoke-lib.sh, and no directive-free mechanism exists
# for variables set across a source boundary (the SC2154 wiki's own remedy).
shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
		rc=0; \
		(cd scripts && shellcheck *.sh multipi multipi-approve lib/*.sh policy-shims/git policy-shims/gh policy-shims/lib/*.sh ../tests/fake-gh ../tests/fake-pi ../tests/smoke-scratch.sh ../tests/smoke.sh ../tests/fixtures/serial-overlap-pin.sh ../tests/fixtures/serial-overlap-stress.sh) || rc=1; \
		(cd scripts && shellcheck --severity=warning ../tests/smoke-lib.sh ../tests/smoke-runner.sh ../tests/smoke-parts/*.sh) || rc=1; \
		exit $$rc; \
	else \
		echo "WARNING: shellcheck not installed — skipping. Install it; the loop must not silently skip."; \
	fi

smoke:
	bash tests/smoke.sh

hygiene:
	bash tests/hygiene.sh

.PHONY: check install shellcheck smoke hygiene
