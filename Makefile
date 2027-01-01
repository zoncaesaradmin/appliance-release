SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

VERIFY_LOG_DIR := $(CURDIR)/.run/logs
VERIFY_SHELL_LOG := $(VERIFY_LOG_DIR)/verify-shell.log
VERIFY_HELP_LOG := $(VERIFY_LOG_DIR)/verify-help.log
VERIFY_JSON_LOG := $(VERIFY_LOG_DIR)/verify-json.log
VERIFY_RELEASE_ARTIFACTS_LOG := $(VERIFY_LOG_DIR)/verify-release-artifacts.log
RELEASE_SKILL_SCRIPT_DIR := .agents/skills/release/scripts

# Full product sequence for CI: bootstrap → build → publish.
# Inject DEV_*, RELEASE_WORK_ROOT, PRODUCT_VERSION (optional), etc. in the
# runner environment. Aborts on the first failing step (.SHELLFLAGS).
.PHONY: build-and-publish
build-and-publish:
	bash ./scripts/bootstrap-build-host.sh
	bash ./scripts/build-full-bundle.sh
	bash ./scripts/publish-release.sh

# Explicit developer/CI suite; release scripts run it only with --verify-local.
.PHONY: verify-api
verify-api:
	@source ./scripts/lib/zon-workspace.sh; \
	code_dir="$$(zon_workspace_repo appliance-code)"; \
	$(MAKE) -C "$$code_dir" verify-api

# Offline build-host dependency seeds (deps/*). Online machine → LAN Artifact Server.
# TARGET_ARCH is required (amd64|arm64) — no default. Each package seeds only that arch.
#   TARGET_ARCH=amd64 make seed-build-deps
#   TARGET_ARCH=arm64 make seed-build-deps
#
# development-container is always built on the host (bootstrap tooling).
# RUN-heavy packages (artifact-server-bases, service-build-bases):
#   - same-arch host → inside arch-matched dev-build (run-in-dev-build.sh)
#   - cross-arch host → host podman build --arch + binfmt
#     (nested podman under qemu-emulated tooling fails: reexec ENOENT)
# A seed package is a dependency directory with its own Makefile.  Empty
# script-only remnants (for example git-runtime-container and workflows) must
# not enter the build/clean loops as if they were seed packages.
DEPS := $(sort $(patsubst deps/%/Makefile,%,$(wildcard deps/*/Makefile)))
SEED_IN_TOOLING_DEPS := artifact-server-bases service-build-bases kube-vip blob-storage

.PHONY: list-deps seed-build-deps seed-build-deps-build seed-build-deps-push seed-build-deps-login freeze-third-party
list-deps:
	@for d in $(DEPS); do echo "$$d"; done

seed-build-deps-login:
	@bash -c 'source ./scripts/deps-common.sh && deps_oci_login'

# Build order: tooling image first on the host, then remaining deps.
seed-build-deps-build:
	@if [ -z "$(TARGET_ARCH)" ]; then echo "seed-build-deps: TARGET_ARCH is required (amd64|arm64)" >&2; exit 2; fi
	@source ./scripts/lib/zon-workspace.sh; zon_seed_code_repo >/dev/null
	@set -e; \
	host_arch="$$(bash -c 'source ./scripts/deps-common.sh && deps_host_arch')"; \
	if echo " $(DEPS) " | grep -q ' development-container '; then \
		echo "==> build deps/development-container (TARGET_ARCH=$(TARGET_ARCH)) [host]"; \
		bash -c 'source ./scripts/deps-common.sh && deps_require_build_arch_runnable "$(TARGET_ARCH)"'; \
		$(MAKE) -C deps/development-container build TARGET_ARCH=$(TARGET_ARCH); \
	fi; \
	for d in $(DEPS); do \
		[ "$$d" = "development-container" ] && continue; \
		case " $(SEED_IN_TOOLING_DEPS) " in \
			*" $$d "*) \
				if [ "$$host_arch" = "$(TARGET_ARCH)" ]; then \
					echo "==> build deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [in dev-build]"; \
					if [ "$$d" = "service-build-bases" ]; then UI_NPM_SOURCE_DIR="$$(bash -c 'source ./scripts/lib/ui-npm-deps.sh; ui_npm_deps_source_dir')"; export UI_NPM_SOURCE_DIR; fi; \
					bash ./scripts/run-in-dev-build.sh make -C deps/$$d build TARGET_ARCH=$(TARGET_ARCH); \
				else \
					echo "==> build deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [host+qemu; nested build under foreign-arch tooling unsupported]"; \
					bash -c 'source ./scripts/deps-common.sh && deps_require_build_arch_runnable "$(TARGET_ARCH)"'; \
					$(MAKE) -C deps/$$d build TARGET_ARCH=$(TARGET_ARCH); \
				fi; \
				;; \
			*) \
				echo "==> build deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [host]"; \
				$(MAKE) -C deps/$$d build TARGET_ARCH=$(TARGET_ARCH); \
				;; \
		esac; \
	done

seed-build-deps-push:
	@if [ -z "$(TARGET_ARCH)" ]; then echo "seed-build-deps: TARGET_ARCH is required (amd64|arm64)" >&2; exit 2; fi
	@set -e; \
	host_arch="$$(bash -c 'source ./scripts/deps-common.sh && deps_host_arch')"; \
	if echo " $(DEPS) " | grep -q ' development-container '; then \
		echo "==> push deps/development-container (TARGET_ARCH=$(TARGET_ARCH)) [host]"; \
		$(MAKE) -C deps/development-container push TARGET_ARCH=$(TARGET_ARCH); \
	fi; \
	for d in $(DEPS); do \
		[ "$$d" = "development-container" ] && continue; \
		case " $(SEED_IN_TOOLING_DEPS) " in \
			*" $$d "*) \
				if [ "$$host_arch" = "$(TARGET_ARCH)" ]; then \
					echo "==> push deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [in dev-build]"; \
					if [ "$$d" = "service-build-bases" ]; then UI_NPM_SOURCE_DIR="$$(bash -c 'source ./scripts/lib/ui-npm-deps.sh; ui_npm_deps_source_dir')"; export UI_NPM_SOURCE_DIR; fi; \
					bash ./scripts/run-in-dev-build.sh make -C deps/$$d push TARGET_ARCH=$(TARGET_ARCH); \
				else \
					echo "==> push deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [host]"; \
					$(MAKE) -C deps/$$d push TARGET_ARCH=$(TARGET_ARCH); \
				fi; \
				;; \
			*) \
				echo "==> push deps/$$d (TARGET_ARCH=$(TARGET_ARCH)) [host]"; \
				$(MAKE) -C deps/$$d push TARGET_ARCH=$(TARGET_ARCH); \
				;; \
		esac; \
	done

# Build every deps package then publish to DEV_REGISTRY (OCI + files API).
seed-build-deps: seed-build-deps-build
	$(MAKE) seed-build-deps-login
	$(MAKE) seed-build-deps-push

# Mirror the first-party app releases from the lock on a connected machine.
.PHONY: mirror-zonapps
mirror-zonapps:
	python3 scripts/stage-zonapps.py --arch "$(TARGET_ARCH)" mirror

# Durable third-party packaging freeze (product vs upstream).
# Requires TARGET_ARCH and the same DEV_*/OFFLINE_BUILD env as build-full-bundle.
# One-time prerequisite: bash ./scripts/bootstrap-build-host.sh
# Optional: THIRD_PARTY_FREEZE_ROOT (default /var/cache/zon-third-party).
# For vLLM / private-ai: APPLIANCE_PACKS=foundation,acc-llm (all → std-llm only).
#   TARGET_ARCH=arm64 APPLIANCE_PACKS=foundation,acc-llm make freeze-third-party
freeze-third-party:
	@if [ -z "$(TARGET_ARCH)" ]; then echo "freeze-third-party: TARGET_ARCH is required (amd64|arm64)" >&2; exit 2; fi
	TARGET_ARCH="$(TARGET_ARCH)" \
	THIRD_PARTY_FREEZE_ROOT="$(if $(THIRD_PARTY_FREEZE_ROOT),$(THIRD_PARTY_FREEZE_ROOT),/var/cache/zon-third-party)" \
	THIRD_PARTY_FREEZE_MODE="$(if $(THIRD_PARTY_FREEZE_MODE),$(THIRD_PARTY_FREEZE_MODE),auto)" \
	bash ./scripts/freeze-third-party.sh

.PHONY: verify-shell
verify-shell:
	@while IFS= read -r script; do bash -n "$$script"; done < <(find scripts deps "$(RELEASE_SKILL_SCRIPT_DIR)" -type f -name '*.sh' | LC_ALL=C sort)
	@bash -n scripts/hermes/appliance-run
	@bash -n configs/product-bundle.sample.env
	@bash -n configs/product-bundle.ci.env
	@PYTHONPYCACHEPREFIX="$(CURDIR)/.run/pycache" python3 -m py_compile $$(find scripts "$(RELEASE_SKILL_SCRIPT_DIR)" -type f -name '*.py' | LC_ALL=C sort)

.PHONY: verify-help
verify-help:
	@for script in $$(find scripts -type f -name '*.sh' | LC_ALL=C sort); do \
		bash "$$script" --help >/dev/null; \
	done
	@bash scripts/hermes/appliance-run --help >/dev/null
	@python3 scripts/update-zonapp.py --help >/dev/null
	@for script in $$(find "$(RELEASE_SKILL_SCRIPT_DIR)" -type f -name '*.sh' | LC_ALL=C sort); do \
		bash "$$script" --help >/dev/null; \
	done
	@bash scripts/install-release.sh --help | grep -q -- '--appliance-name'
	@bash scripts/install-release.sh --help | grep -q -- 'appliance-name'
	@bash scripts/publish-release.sh --help | grep -q -- 'DEV_REGISTRY'
	@bash scripts/publish-release.sh --help | grep -q -- 'appliance file API'
	@bash scripts/publish-release.sh --help | grep -q -- 'static_http'
	@bash scripts/test-appliance-packs.sh
	@bash scripts/test-install-release-index.sh
	@bash scripts/test-fs-link.sh
	@bash scripts/test-third-party-freeze.sh
	@bash deps/development-container/scripts/test-storage-conf.sh

.PHONY: verify-json
verify-json:
	@python3 -c 'import json; from pathlib import Path; [json.load(path.open("r", encoding="utf-8")) for path in sorted(Path("docs").rglob("*.json"))]'

.PHONY: verify-release-artifacts
verify-release-artifacts:
	@python3 scripts/test-aws-private.py
	@bash scripts/test-pinned-source.sh
	@bash scripts/test-release-signing.sh
	@PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-stage-zonapps.py
	@python3 scripts/test-hermes-appliance-run.py
	@python3 scripts/test-update-zonapp.py
	@python3 scripts/test-runtime-packages.py
	@python3 scripts/test-arch-scoped-build-cache-tags.py
	@python3 scripts/test-online-build-retry-scope.py
	@python3 scripts/test-oci-relabel-noop.py
	@python3 scripts/test-publish-release-static-http.py
	@python3 scripts/test-monitor-public-ha.py
	@python3 scripts/lib/resolve_pack_artifacts_test.py
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_validate_release_artifacts.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_summarize_release_run.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_verification_results.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_verify_target.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_verification_boundary.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_release_helpers.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_installed_api_checks.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_mini_app_sessions.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_verify_client_access.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_live_release_repo_preflight.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_build_and_publish_config.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_detect_build_log_artifacts.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_bundle_store_mode.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_appliance_files_bundle_store.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_shell_quote_env.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_install_public_helper_config.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_clean_reinstall.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_target_host_cluster.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_run_release_loop.py"
	@python3 "$(RELEASE_SKILL_SCRIPT_DIR)/test_repair_release_failure.py"

.PHONY: verify-aws-infra
verify-aws-infra:
	@terraform fmt -check -recursive infra/aws
	@set -e; scratch=$$(mktemp -d); trap 'rm -rf -- "$$scratch"' EXIT; \
	mkdir "$$scratch/providers"; export TF_PLUGIN_CACHE_DIR="$$scratch/providers"; \
	for scope in state regional cluster; do \
		export TF_DATA_DIR="$$scratch/$$scope"; \
		terraform -chdir=infra/aws/$$scope init -backend=false -input=false -lockfile=readonly -no-color && \
		terraform -chdir=infra/aws/$$scope validate -no-color && \
		terraform -chdir=infra/aws/$$scope test -no-color || exit 1; \
	done

.PHONY: verify
verify:
	@set -e; \
	mkdir -p "$(VERIFY_LOG_DIR)"; \
	echo "verify stage: shell syntax"; \
	if ! $(MAKE) --no-print-directory verify-shell >"$(VERIFY_SHELL_LOG)" 2>&1; then \
		echo "verify: shell syntax failed; inspect $(VERIFY_SHELL_LOG)"; \
		exit 1; \
	fi; \
	echo "verify stage: shell syntax passed"; \
	echo "verify stage: script help smoke"; \
	if ! $(MAKE) --no-print-directory verify-help >"$(VERIFY_HELP_LOG)" 2>&1; then \
		echo "verify: script help smoke failed; inspect $(VERIFY_HELP_LOG)"; \
		exit 1; \
	fi; \
	echo "verify stage: script help smoke passed"; \
	echo "verify stage: JSON examples"; \
	if ! $(MAKE) --no-print-directory verify-json >"$(VERIFY_JSON_LOG)" 2>&1; then \
		echo "verify: JSON examples failed; inspect $(VERIFY_JSON_LOG)"; \
		exit 1; \
	fi; \
	echo "verify stage: JSON examples passed"; \
	echo "verify stage: release artifact validation"; \
	if ! $(MAKE) --no-print-directory verify-release-artifacts >"$(VERIFY_RELEASE_ARTIFACTS_LOG)" 2>&1; then \
		echo "verify: release artifact validation failed; inspect $(VERIFY_RELEASE_ARTIFACTS_LOG)"; \
		exit 1; \
	fi; \
	echo "verify stage: release artifact validation passed"; \
	echo "verify stage: clean"; \
	$(MAKE) --no-print-directory clean >/dev/null 2>&1; \
	echo "verify stage: clean passed"; \
	echo "verify: all local checks passed"

define resolve-zonctl
zonctl="$${ZONCTL_BINARY:-}"; \
if [[ -z "$$zonctl" ]]; then \
	source ./scripts/lib/zon-workspace.sh; \
	ctl_dir="$$(zon_workspace_repo appliance-ctl)"; \
	zonctl="$$ctl_dir/bin/zonctl"; \
fi; \
if [[ ! -x "$$zonctl" ]]; then \
	echo "Missing zonctl binary at $$zonctl; build appliance-ctl or supply ZONCTL_BINARY" >&2; \
	exit 1; \
fi
endef

.PHONY: assemble-bundle
assemble-bundle:
	@if [ -z "$${BUNDLE_CONFIG:-}" ]; then \
		echo "assemble-bundle: set BUNDLE_CONFIG=/abs/path/to/bundle-assembly.json" >&2; \
		exit 2; \
	fi
	@$(resolve-zonctl); \
	"$$zonctl" assemble-bundle --config "$${BUNDLE_CONFIG}"

.PHONY: init-bundle-workspace
init-bundle-workspace:
	@if [ -z "$${WORKDIR:-}" ]; then \
		echo "init-bundle-workspace: set WORKDIR=/abs/path/to/workspace" >&2; \
		exit 2; \
	fi
	@$(resolve-zonctl); \
	bash ./scripts/init-bundle-workspace.sh \
		--workdir "$${WORKDIR}" \
		--zonctl-binary "$$zonctl" \
		--helm-binary "$${HELM_BINARY:-}" \
		$${PRODUCT_VERSION:+--product-version "$${PRODUCT_VERSION}"} \
		$${CONTROL_PLANE_IMAGE_REF:+--control-plane-image-ref "$${CONTROL_PLANE_IMAGE_REF}"} \
		$${OS_VERSION:+--os-version "$${OS_VERSION}"}

# Deprecated alias.
.PHONY: init-simple-workspace
init-simple-workspace: init-bundle-workspace

.PHONY: product-bundle
product-bundle:
	@if [ -z "$${CONFIG:-}" ]; then \
		echo "product-bundle: set CONFIG=/abs/path/to/product-bundle.env" >&2; \
		exit 2; \
	fi
	bash ./scripts/assemble-product-bundle.sh --config "$${CONFIG}"

.PHONY: verify-bundle
verify-bundle:
	@if [ -z "$${BUNDLE_DIR:-}" ] || [ -z "$${PUBLIC_KEY:-}" ]; then \
		echo "verify-bundle: set BUNDLE_DIR=/abs/path/to/bundle and PUBLIC_KEY=/abs/path/to/release-signing.pub" >&2; \
		exit 2; \
	fi
	@$(resolve-zonctl); \
	"$$zonctl" verify-bundle --bundle-dir "$${BUNDLE_DIR}" --public-key "$${PUBLIC_KEY}"

.PHONY: clean seed-build-deps-clean
seed-build-deps-clean:
	@for d in $(DEPS); do \
		echo "==> clean deps/$$d"; \
		$(MAKE) -C deps/$$d clean || true; \
	done
	@rm -rf deps/*/.staging

clean: seed-build-deps-clean
	rm -rf bin .run
	rm -rf bin .agents/.DS_Store
