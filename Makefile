SHELL := /bin/bash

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
# tests/smoke.sh runs at --severity=warning. Its info-level notes are the suite's
# deliberate `&& pass || fail` idiom: 823 of them, 610 at top level. A per-statement
# directive is not feasible; a file-level disable is forbidden. The rest of the tree
# keeps the default strictness. Triage policy: docs/DECISIONS.md, ticket #236.
shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
		rc=0; \
		(cd scripts && shellcheck *.sh multipi multipi-approve lib/*.sh policy-shims/git policy-shims/gh policy-shims/lib/*.sh ../tests/fake-gh ../tests/fake-pi ../tests/smoke-scratch.sh) || rc=1; \
		(cd scripts && shellcheck --severity=warning ../tests/smoke.sh) || rc=1; \
		exit $$rc; \
	else \
		echo "WARNING: shellcheck not installed — skipping. Install it; the loop must not silently skip."; \
	fi

smoke:
	bash tests/smoke.sh

hygiene:
	bash tests/hygiene.sh

.PHONY: check install shellcheck smoke hygiene
