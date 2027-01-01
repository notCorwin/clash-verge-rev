.PHONY: build release test app run clean

APP_VERSION ?= 2.6.1
BUILD_NUMBER ?= 1
TEST_ARGS ?=

build:
	swift build --product ClashVerge
	swift build --product ClashVergeNetworkExtension
	swift build --product ClashVergeScriptRunner

release:
	swift build -c release --product ClashVerge
	swift build -c release --product ClashVergeNetworkExtension
	swift build -c release --product ClashVergeScriptRunner

test:
	./scripts/run-tests.sh $(TEST_ARGS)

run: build
	CLASH_VERGE_DEV=1 swift run --skip-build ClashVerge

# Builds build/ClashVerge.app. Set MIHOMO_BINARY=/path/to/mihomo to embed a core
# (or stage it at Resources/verge-mihomo, Resources/bin/verge-mihomo or bin/verge-mihomo).
# Set SIGN_IDENTITY (Developer ID Application / Apple Development / Apple Distribution)
# plus APP_PROVISIONING_PROFILE / EXTENSION_PROVISIONING_PROFILE for a build whose
# Network Extension can be activated by macOS; TEAM_ID is required when the identity
# has no trailing "(TEAMID)" (e.g. a certificate hash). Optional: SIGNING_TYPE,
# NOTARY_PROFILE (developer-id only), APP_VERSION, BUILD_NUMBER, ARCHS.
# python3 is required for profile/JSON validation. The app-store branch is only for
# local signing/testing because the main app is not sandboxed.
app:
	APP_VERSION="$(APP_VERSION)" BUILD_NUMBER="$(BUILD_NUMBER)" ARCHS="$(ARCHS)" \
		SIGNING_TYPE="$(SIGNING_TYPE)" TEAM_ID="$(TEAM_ID)" ./scripts/build-app.sh release

clean:
	swift package clean
	rm -rf build
