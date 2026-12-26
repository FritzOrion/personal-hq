# Atrium developer commands. Run `make help` to list them.
.PHONY: help bootstrap privacy-check gen build build-mac build-ios build-ipad test test-ios test-scripts test-docker \
	test-sync-service restore-drill snapshots shot shots contrast hitches iphone signin-test-app lint format check

# Use the full Xcode even when xcode-select points at the Command Line Tools (CLAUDE.md, Environment).
DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
export DEVELOPER_DIR

IPHONE ?= iPhone 18 Pro
IPAD ?= iPad Pro 13-inch (M5)
# Snapshot recording: missing (default), all, failed or never.
RECORD ?= missing
# `make shot`: the image's name, and launch arguments (CLAUDE.md), e.g. ARGS="-AtriumLink atrium://gallery/controls".
SHOT ?= shot
ARGS ?=
DERIVED := build/DerivedData
# SQLiteData's dependencies use Swift macros. Xcode asks a person to trust each macro package, which a
# script can't do, so command-line builds skip that check. They run the same macros, pinned in
# Package.resolved, that `make test` already runs.
MACROS := -skipMacroValidation
XCODEBUILD := xcodebuild -quiet $(MACROS) -project Atrium.xcodeproj -scheme Atrium -derivedDataPath $(DERIVED)
SWIFT_SOURCES := App Packages/AtriumKit/Sources Packages/AtriumKit/Tests Packages/AtriumKit/Package.swift
# The Linux image for `make test-docker`: the official Swift image matching Xcode's toolchain (ADR 0014).
SWIFT_IMAGE ?= swift:6.4.4-noble
ATRIUMKIT := $(CURDIR)/Packages/AtriumKit

help: ## List the commands
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-17s %s\n", $$1, $$2}'

bootstrap: ## Turn on the privacy hooks (run once per clone)
	git config core.hooksPath .githooks
	chmod +x .githooks/* scripts/*.sh
	@test -f private/denylist.txt || echo "Note: private/denylist.txt is missing, so the privacy check will block commits until it's restored (see CLAUDE.md)."

privacy-check: ## Check staged files and the git identity for personal data and secrets
	scripts/privacy-check.sh --staged

gen: ## Generate Atrium.xcodeproj from project.yml (needs XcodeGen)
	xcodegen generate --quiet

build: build-mac build-ios build-ipad ## Build for Mac, iPhone and iPad

build-mac: gen ## Build the Mac app
	$(XCODEBUILD) -destination 'platform=macOS' build

build-ios: gen ## Build for the iPhone simulator
	$(XCODEBUILD) -destination 'platform=iOS Simulator,name=$(IPHONE),OS=latest' build

build-ipad: gen ## Build for the iPad simulator
	$(XCODEBUILD) -destination 'platform=iOS Simulator,name=$(IPAD),OS=latest' build

# The import check fails the build when a target imports a module it doesn't declare, which keeps
# feature modules from importing each other.
test: ## Run the unit tests on the Mac
	cd Packages/AtriumKit && swift test --explicit-target-dependency-import-check error

# Tests whose subject only exists on iOS, such as keeping Atrium's folders out of device backups. Like the
# snapshots, they use Xcode's default DerivedData.
test-ios: ## Run the tests that need iOS on the iPhone simulator
	cd Packages/AtriumKit && xcodebuild -quiet $(MACROS) test -scheme AtriumKit \
		-destination 'platform=iOS Simulator,name=$(IPHONE),OS=latest' \
		-only-testing:CoreTests -only-testing:WebEmbeddingTests

test-scripts: ## Test the privacy check, with macOS's bash 3.2
	/bin/bash scripts/test-privacy-check.sh

# Only the package's manifest, sources and tests go in, read-only, with no network. On Linux the
# manifest declares just the portable targets. Builds are cached in the atrium-swift-build volume.
test-docker: ## Run the portable Swift tests and the script tests in a Linux container
	@docker info >/dev/null 2>&1 || { echo "Docker isn't running. Start Docker Desktop, then try again." >&2; exit 1; }
	docker run --rm --network none \
		-v "$(ATRIUMKIT)/Package.swift:/src/Package.swift:ro" \
		-v "$(ATRIUMKIT)/Sources:/src/Sources:ro" \
		-v "$(ATRIUMKIT)/Tests:/src/Tests:ro" \
		-v "$(CURDIR)/scripts:/scripts:ro" \
		-v atrium-swift-build:/build \
		-w /src $(SWIFT_IMAGE) \
		bash -c 'swift test --scratch-path /build && bash /scripts/test-privacy-check.sh'

# Runs on Cloudflare's own runtime on this Mac, with no account. server/sync/local.env keeps its developer tool from sending
# usage figures.
test-sync-service: ## Check the sync service's types and run its tests (needs Node 24 and pnpm)
	cd server/sync && pnpm install --frozen-lockfile && pnpm check

# Each half runs in a process of its own (RestoreDrill.swift). The made-up backup, its recovery code and what it holds stay
# in build/restore-drill. The first Release build takes about four minutes.
RESTORE_DRILL := cd Packages/AtriumKit && ATRIUM_RESTORE_DRILL="$(CURDIR)/build/restore-drill" \
	swift test -c release -Xswiftc -enable-testing
restore-drill: ## Back up 50,000 made-up items, delete them, and restore them with only the file and the code
	$(RESTORE_DRILL) --filter RestoreDrill/backUp
	$(RESTORE_DRILL) --skip-build --filter RestoreDrill/restore

# Uses Xcode's default DerivedData: the simulator can't load test bundles from inside ~/Documents.
snapshots: ## Run the snapshot tests on the iPhone simulator (RECORD=all re-records)
	cd Packages/AtriumKit && TEST_RUNNER_SNAPSHOT_TESTING_RECORD=$(RECORD) xcodebuild -quiet $(MACROS) test -scheme AtriumKit \
		-destination 'platform=iOS Simulator,name=$(IPHONE),OS=latest' -only-testing:SnapshotTests

shot: build-ios ## Build, then screenshot one screen on the iPhone simulator (SHOT=name ARGS="...")
	scripts/shots.sh --one "$(SHOT)" $(ARGS)

shots: build-ios ## Screenshot every phase and accessibility mode on iPhone and iPad
	scripts/shots.sh

# Reads the text in the screenshots and measures it from the pixels, glass included (spike C3). It lists
# lines to look at; some are exempt, such as disabled buttons (see the top of scripts/contrast.swift).
contrast: ## List the words in `make shots`' images that measure under 4.5:1
	@mkdir -p build
	xcrun swiftc -O scripts/contrast.swift -o build/contrast
	build/contrast --json build/contrast.json build/shots/*.png

# Spike C3 (ADR 0022): Instruments records the smoothness tour in a Release build, which runs as the owner's
# copy does, built for this Mac only. Atrium's window comes to the front for about a minute, so leave the Mac
# alone while it records.
hitches: gen ## Record the smoothness tour on the Mac and report its hitches (Atrium comes to the front)
	xcodebuild -quiet $(MACROS) -project Atrium.xcodeproj -scheme Atrium -configuration Release ONLY_ACTIVE_ARCH=YES \
		-derivedDataPath build/Release -destination 'platform=macOS' build
	scripts/hitches.sh build/Release/Build/Products/Release/Atrium.app $(ARGS)

iphone: gen ## Build Atrium and install it on the paired iPhone (needs your team in Config/Private.xcconfig)
	scripts/install-iphone.sh

# Spike C1's 30-day sign-in test runs in a copy of the Mac app with its own bundle ID, name and link scheme
# (ADR 0020), so its saved sign-ins live apart from Atrium's and rebuilding Atrium can't touch them. It stays
# ad-hoc signed, even when Config/Private.xcconfig has a team: macOS ties an app's data to its signature. A
# rebuild may still look like a different app to macOS, so rebuild it only to fix the test itself.
SIGNIN_TEST_APP := $(HOME)/Applications/Atrium Sign-in Test.app
signin-test-app: gen ## Build the Mac sign-in test app (spike C1) into ~/Applications
	xcodebuild -quiet $(MACROS) -project Atrium.xcodeproj -scheme Atrium -configuration Release \
		-derivedDataPath build/SignInTest -destination 'platform=macOS' \
		ATRIUM_CODE_SIGN_STYLE=Manual ATRIUM_CODE_SIGN_IDENTITY=- ATRIUM_DEVELOPMENT_TEAM= ATRIUM_ENTITLEMENTS= \
		ATRIUM_BUNDLE_ID_SUFFIX=.signintest ATRIUM_APP_DISPLAY_NAME="Atrium Sign-in Test" ATRIUM_URL_SCHEME=atrium-signin-test build
	mkdir -p "$(HOME)/Applications"
	rm -rf "$(SIGNIN_TEST_APP)"
	ditto build/SignInTest/Build/Products/Release/Atrium.app "$(SIGNIN_TEST_APP)"
	@echo "Built $(SIGNIN_TEST_APP)"

# The `.shadow` modifier gives every layer inside a view a shadow of its own (ADR 0022). A shape style's shadow,
# `.fill(color.shadow(.drop(...)))`, falls from that one shape, so the check lets `.shadow(.` through.
lint: ## Check formatting with swift-format, and that no view takes the .shadow modifier
	xcrun swift-format lint --recursive --strict $(SWIFT_SOURCES)
	@if grep -rn -E '\.shadow\(([^.]|$$)' $(SWIFT_SOURCES); then \
		echo "No view takes the .shadow modifier (ADR 0022). It shadows each layer inside the view, the text too, and scrolling past those shadows made frames late. Give a shape's fill a drop shadow instead, as the primary button does." >&2; \
		exit 1; \
	fi

format: ## Reformat the Swift code with swift-format
	xcrun swift-format format --recursive --in-place $(SWIFT_SOURCES)

check: lint test test-scripts test-docker test-sync-service test-ios snapshots build ## Run every automated check (before a commit)
