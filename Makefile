SHELL := /bin/zsh
PROJECT := Darter.xcodeproj
SCHEME := Darter
DOCUMENT_UI_SCHEME := DarterDocumentOpenUI
APP_BUNDLE_IDENTIFIER ?= com.huruizhi.Darter
DERIVED_DATA := $(CURDIR)/build/DerivedData
ARTIFACTS_DIR ?= $(CURDIR)/artifacts
CAPTURE := $(CURDIR)/scripts/ci/run-and-capture.sh
CAPTURE_DERIVED := INKORA_DERIVED_DATA="$(DERIVED_DATA)" "$(CAPTURE)"
UI_LOCK := $(CURDIR)/scripts/ci/with-ui-lock.sh
UI_PREFLIGHT := $(CURDIR)/scripts/ci/ui-preflight.sh
PNPM_VERSION := 11.25.0
PNPM := $(CURDIR)/.tools/node_modules/.bin/pnpm
NATIVE_RESULT := $(ARTIFACTS_DIR)/test-results/native.xcresult
DOCUMENT_UI_RESULT := $(ARTIFACTS_DIR)/test-results/document-open-ui.xcresult
BRIDGE_RESULT := $(ARTIFACTS_DIR)/test-results/bridge-native.xcresult
PERF_SAMPLES_DIR := $(CURDIR)/build/perf-samples
PERF_RESULTS_DIR := $(CURDIR)/build/perf-results
NATIVE_PERF_RESULT := $(ARTIFACTS_DIR)/test-results/native-perf.xcresult
WEBVIEW_PERF_RESULT := $(ARTIFACTS_DIR)/test-results/webview-perf.xcresult
LAUNCH_PERF_RESULT := $(ARTIFACTS_DIR)/test-results/launch-perf.xcresult
LAUNCH_PERF_BUNDLE_IDENTIFIER := com.huruizhi.Darter.UITesting
PRODUCTION_WK_SIZES ?= small,medium,large,large-crlf
PERF_STRICT := $(if $(filter 1,$(INKORA_PERF_STRICT)),--fail,)

.PHONY: setup lint test test-editor test-bridge test-native test-document-open-ui test-ui \
	test-ui-release test-non-ui release-bundle-check test-ci test-all \
	build build-release run clean generate editor-build prepare-artifacts prepare-build-dir require-xcode \
	perf-samples perf-compare bench bench-full

setup: require-xcode
	HOMEBREW_NO_AUTO_UPDATE=1 brew bundle install --no-upgrade
	npm install --prefix "$(CURDIR)/.tools" --no-save --no-package-lock pnpm@$(PNPM_VERSION)
	$(PNPM) --dir editor install --frozen-lockfile
	$(MAKE) editor-build
	xcodegen generate

lint:
	xcrun swift-format lint --strict --recursive app/Sources tests/InkoraTests tests/InkoraUITests
	$(PNPM) --dir editor lint

test: test-all

test-editor: editor-build prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE) editor \
		$(PNPM) --dir editor exec vitest run --exclude src/bridge.test.ts

test-bridge: editor-build generate require-xcode prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE) bridge-editor \
		$(PNPM) --dir editor exec vitest run src/bridge.test.ts
	rm -rf "$(BRIDGE_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(BRIDGE_RESULT)" \
		$(CAPTURE_DERIVED) bridge-native \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(BRIDGE_RESULT)" \
		-only-testing:DarterTests/BridgeProtocolTests test

test-native: editor-build generate require-xcode prepare-artifacts
	rm -rf "$(NATIVE_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(NATIVE_RESULT)" \
		$(CAPTURE_DERIVED) native \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(NATIVE_RESULT)" -only-testing:DarterTests test

test-document-open-ui: editor-build generate require-xcode prepare-artifacts
	rm -rf "$(DOCUMENT_UI_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(DOCUMENT_UI_RESULT)" \
		INKORA_EXPORT_UI_ATTACHMENTS=1 TEST_RUNNER_INKORA_MARKDOWN_SNAPSHOT_SOURCE="$(HOME)/Library/Containers/com.huruizhi.Darter.UITesting/Data/tmp/inkora-acceptance/current.md" \
		$(CAPTURE_DERIVED) document-open-ui \
		$(UI_LOCK) $(UI_PREFLIGHT) xcuitest \
		xcodebuild -quiet -project $(PROJECT) -scheme $(DOCUMENT_UI_SCHEME) \
		INKORA_BUNDLE_IDENTIFIER=com.huruizhi.Darter.UITesting \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(DOCUMENT_UI_RESULT)" \
		-only-testing:DarterUITests/DocumentOpenUITests \
		-only-testing:DarterUITests/RecentFilesUITests \
		-only-testing:DarterUITests/AcceptanceUITests test

test-ui: APP_BUNDLE_IDENTIFIER := com.huruizhi.Darter.UITesting
test-ui: build prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE_DERIVED) ui \
		$(UI_LOCK) $(UI_PREFLIGHT) desktop \
		tests/ci/ui-launch-smoke.sh \
		"$(DERIVED_DATA)/Build/Products/Debug/Darter.app"

# Existing archive/export packages must be checked without rebuilding or changing
# their signing identity. Release scripts already sanitize/capture command output.
ifneq ($(strip $(RELEASE_APP_BUNDLE)),)
release-bundle-check:
	tests/ci/editor-bundle-smoke.sh "$(RELEASE_APP_BUNDLE)"
else
release-bundle-check: APP_BUNDLE_IDENTIFIER := com.huruizhi.Darter.UITesting
release-bundle-check: build-release prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE) release-bundle \
		tests/ci/editor-bundle-smoke.sh \
		"$(DERIVED_DATA)/Build/Products/Release/Darter.app"
endif

test-ui-release: APP_BUNDLE_IDENTIFIER := com.huruizhi.Darter.UITesting
test-ui-release: release-bundle-check
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE_DERIVED) ui-release \
		$(UI_LOCK) $(UI_PREFLIGHT) desktop \
		tests/ci/ui-launch-smoke.sh \
		"$(DERIVED_DATA)/Build/Products/Release/Darter.app"

test-ci: prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" tests/ci/entrypoint-smoke.sh
	tests/ci/derived-apps-smoke.sh
	tests/ci/release-smoke.sh
	python3 tests/ci/release-scheme-smoke.py
	tests/ci/ui-lock-smoke.sh
	node scripts/perf/compare-baseline.test.mjs

# Non-UI CI path: every suite that does not touch the desktop.
test-non-ui: test-editor test-bridge test-native test-ci

# test-ui is intentionally excluded: every XCUITest case in
# test-document-open-ui already launches the Debug app. Run `make test-ui`
# manually if needed.
test-all: test-editor test-bridge test-native test-document-open-ui test-ci

build: editor-build generate require-xcode prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE_DERIVED) build-debug \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		INKORA_BUNDLE_IDENTIFIER=$(APP_BUNDLE_IDENTIFIER) \
		-configuration Debug -derivedDataPath "$(DERIVED_DATA)" build

build-release: editor-build generate require-xcode prepare-artifacts
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE_DERIVED) build-release \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		INKORA_BUNDLE_IDENTIFIER=$(APP_BUNDLE_IDENTIFIER) \
		-configuration Release -derivedDataPath "$(DERIVED_DATA)" build

run: build
	open "$(DERIVED_DATA)/Build/Products/Debug/Darter.app"

editor-build: prepare-build-dir
	$(PNPM) --dir editor build

generate: prepare-build-dir
	xcodegen generate

prepare-build-dir:
	mkdir -p "$(CURDIR)/build" && touch "$(CURDIR)/build/.metadata_never_index"
	"$(CURDIR)/scripts/ci/prepare-derived-data.sh" "$(CURDIR)/build"

prepare-artifacts: prepare-build-dir
	mkdir -p "$(ARTIFACTS_DIR)/logs" "$(ARTIFACTS_DIR)/failures" \
		"$(ARTIFACTS_DIR)/test-results" "$(ARTIFACTS_DIR)/screenshots" \
		"$(ARTIFACTS_DIR)/markdown-snapshots"

require-xcode:
	@xcodebuild -version >/dev/null 2>&1 && \
		xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || { \
		echo "Full Xcode with completed license and first-launch setup is required." >&2; \
		echo "Run: sudo xcodebuild -license && sudo xcodebuild -runFirstLaunch" >&2; \
		exit 1; \
	}

clean:
	rm -rf "$(CURDIR)/build" "$(ARTIFACTS_DIR)" editor/dist "$(PROJECT)"

# Performance baselines (INK-023). `make bench` is light, deterministic and
# CI-safe: it never launches the app UI. `make bench-full` adds the WKWebView
# load benchmarks and app launch benchmarks and requires a logged-in desktop
# (CI runner only). Set INKORA_PERF_STRICT=1 to fail on regression instead of
# warning.
perf-samples: prepare-build-dir
	node scripts/perf/generate-samples.mjs --output "$(PERF_SAMPLES_DIR)"

perf-compare:
	mkdir -p "$(ARTIFACTS_DIR)/perf/raw"
	cp "$(PERF_RESULTS_DIR)"/*.json "$(ARTIFACTS_DIR)/perf/raw/"
	cp "$(PERF_SAMPLES_DIR)/manifest.json" "$(ARTIFACTS_DIR)/perf/manifest.json"
	mkdir -p "$(ARTIFACTS_DIR)/perf"
	node scripts/perf/compare-baseline.mjs --results-dir "$(PERF_RESULTS_DIR)" \
		--report "$(ARTIFACTS_DIR)/perf/comparison.md" $(PERF_STRICT)

bench: perf-samples editor-build generate require-xcode prepare-artifacts
	rm -rf "$(PERF_RESULTS_DIR)" "$(ARTIFACTS_DIR)/perf"
	mkdir -p "$(PERF_RESULTS_DIR)"
	node scripts/perf/env-info.mjs --output "$(PERF_RESULTS_DIR)/environment.json"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE) bench-editor \
		env INKORA_PERF_PROFILE=light INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/editor.json" \
		$(PNPM) --dir editor exec vitest run --config vite.perf.config.ts
	rm -f "$(PERF_RESULTS_DIR)/native.json"
	rm -rf "$(NATIVE_PERF_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(NATIVE_PERF_RESULT)" $(CAPTURE_DERIVED) bench-native \
		env INKORA_PERF=1 TEST_RUNNER_INKORA_PERF=1 \
		INKORA_PERF_PROFILE=light TEST_RUNNER_INKORA_PERF_PROFILE=light \
		INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		TEST_RUNNER_INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/native.json" \
		TEST_RUNNER_INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/native.json" \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(NATIVE_PERF_RESULT)" \
		-only-testing:DarterTests/PerformanceBaselineTests test
	$(MAKE) perf-compare

bench-full: bench
	rm -f "$(PERF_RESULTS_DIR)/editor.json"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" $(CAPTURE) bench-editor-full \
		env INKORA_PERF_PROFILE=full INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/editor.json" \
		$(PNPM) --dir editor exec vitest run --config vite.perf.config.ts
	rm -f "$(PERF_RESULTS_DIR)/webview.json"
	rm -rf "$(WEBVIEW_PERF_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(WEBVIEW_PERF_RESULT)" $(CAPTURE_DERIVED) bench-webview \
		env INKORA_PERF=1 TEST_RUNNER_INKORA_PERF=1 \
		INKORA_PERF_PROFILE=full TEST_RUNNER_INKORA_PERF_PROFILE=full \
		INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		TEST_RUNNER_INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/webview.json" \
		TEST_RUNNER_INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/webview.json" \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(WEBVIEW_PERF_RESULT)" \
		-only-testing:DarterTests/PerformanceWebViewTests test
	rm -f "$(PERF_RESULTS_DIR)/launch.json"
	rm -rf "$(LAUNCH_PERF_RESULT)"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(LAUNCH_PERF_RESULT)" $(CAPTURE_DERIVED) bench-launch \
		$(UI_LOCK) $(UI_PREFLIGHT) xcuitest \
		env TEST_RUNNER_INKORA_PERF=1 \
		TEST_RUNNER_INKORA_PERF_PROFILE=full \
		TEST_RUNNER_INKORA_PERF_OUTPUT="$(PERF_RESULTS_DIR)/launch.json" \
		xcodebuild -quiet -project $(PROJECT) -scheme $(DOCUMENT_UI_SCHEME) \
		INKORA_BUNDLE_IDENTIFIER=$(LAUNCH_PERF_BUNDLE_IDENTIFIER) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(LAUNCH_PERF_RESULT)" \
		-only-testing:DarterUITests/PerformanceBaselineUITests test
	xcrun xcresulttool export attachments --path "$(LAUNCH_PERF_RESULT)" \
		--output-path "$(PERF_RESULTS_DIR)/launch-attachments" --filter 'inkora-launch*'
	node scripts/perf/extract-launch-memory.mjs "$(LAUNCH_PERF_RESULT)" "$(PERF_RESULTS_DIR)/launch.json" \
		"$(PERF_RESULTS_DIR)/launch-attachments" "$(LAUNCH_PERF_BUNDLE_IDENTIFIER)"
	$(MAKE) perf-compare

# Direct distribution only; these targets never launch the App.
.PHONY: release-archive release-sign release-notarize release-dmg release-verify release release-dry-run
release-archive release-sign release-notarize release-dmg release-verify release release-dry-run:
	@INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" scripts/release/release.sh $(patsubst release-%,%,$@)

# Current source-authoritative model; deliberately opt-in and separate from
# historical AST/serializer baselines. Does not launch UI or replace make bench.
.PHONY: bench-production-model
bench-production-model: perf-samples
	mkdir -p "$(CURDIR)/build/production-perf"
	node scripts/perf/env-info.mjs --output "$(CURDIR)/build/production-perf/environment.json"
	env INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		python3 scripts/perf/run-production-model.py --pnpm "$(PNPM)"

# Headless WebKit only: deliberately excludes App/XCUITest launch benchmarks.
.PHONY: bench-production-webview
bench-production-webview: perf-samples editor-build generate require-xcode prepare-artifacts
	rm -rf "$(ARTIFACTS_DIR)/test-results/production-perf.xcresult"
	mkdir -p "$(CURDIR)/build/production-perf"
	rm -f "$(CURDIR)/build/production-perf/webview.json"
	node scripts/perf/env-info.mjs --output "$(CURDIR)/build/production-perf/environment.json"
	INKORA_ARTIFACTS_DIR="$(ARTIFACTS_DIR)" INKORA_XCRESULT_PATH="$(ARTIFACTS_DIR)/test-results/production-perf.xcresult" \
		$(CAPTURE_DERIVED) bench-production-webview \
		env INKORA_PERF=1 TEST_RUNNER_INKORA_PERF=1 \
		TEST_RUNNER_INKORA_PRODUCTION_PERF_SIZES="$(PRODUCTION_WK_SIZES)" \
		INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		TEST_RUNNER_INKORA_PERF_SAMPLES_DIR="$(PERF_SAMPLES_DIR)" \
		INKORA_PERF_OUTPUT="$(CURDIR)/build/production-perf/webview.json" \
		TEST_RUNNER_INKORA_PERF_OUTPUT="$(CURDIR)/build/production-perf/webview.json" \
		xcodebuild -quiet -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(ARTIFACTS_DIR)/test-results/production-perf.xcresult" \
		-only-testing:DarterTests/PerformanceWebViewTests/testProductionVisualWorkflowBenchmarks test

# Local staging only. Arguments contain paths/public metadata, never key material.
.PHONY: updates-stage updates-verify test-updates
updates-stage:
	python3 scripts/updates/staging.py --output "$(ARTIFACTS_DIR)/updates/staging" stage $(UPDATE_ARGS)
updates-verify:
	python3 scripts/updates/staging.py --output "$(ARTIFACTS_DIR)/updates/staging" verify $(UPDATE_ARGS)
test-updates:
	python3 -m unittest discover -s tests/updates

.PHONY: updates-manifest updates-manifest-verify test-update-manifest
updates-manifest:
	python3 scripts/updates/manifest.py --output "$(ARTIFACTS_DIR)/updates/manifest" create $(UPDATE_MANIFEST_ARGS)
updates-manifest-verify:
	python3 scripts/updates/manifest.py --output "$(ARTIFACTS_DIR)/updates/manifest" verify $(UPDATE_MANIFEST_ARGS)
test-update-manifest:
	python3 -m unittest discover -s tests/updates -p test_manifest.py
