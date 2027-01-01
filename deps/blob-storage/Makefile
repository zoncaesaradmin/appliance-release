.PHONY: build test login push publish release clean
build:
	bash ./scripts/build.sh
test:
	@test -f .staging/blob-storage-$(TARGET_ARCH).reference
login:
	@bash -c 'source ../../scripts/deps-common.sh && deps_require_var DEV_REGISTRY && deps_require_var DEV_REGISTRY_TOKEN'
push:
	bash ./scripts/push.sh
publish: login
	$(MAKE) push
release:
	$(MAKE) build
	$(MAKE) publish
clean:
	rm -rf .staging
