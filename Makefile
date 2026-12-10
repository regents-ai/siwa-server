.DEFAULT_GOAL := help
.PHONY: help check audit smoke
help:
	@echo "Run make check for every gate before a commit; it is mix precommit."
	@echo "Run make audit to check Hex dependencies against security advisories."
	@echo "Run make smoke for ephemeral-Postgres + Python/Node client parity verification."
	@echo "Release with scripts/deploy.sh (and scripts/deploy-demo.sh) once pushed to origin/main."
# mix precommit compiles with warnings as errors, checks unused locks, formatting,
# Credo, Sobelow, the usage rules, the served services contract, the agent
# clients and the compile-connected xref graph, then installs TypeScript and
# typechecks the site example's TypeScript declarations (typecheck/).
check:
	mix precommit
audit:
	mix audit
smoke:
	./scripts/smoke.sh
