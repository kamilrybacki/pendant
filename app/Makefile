# Build, install and launch the Pendant app from the command line, without opening Xcode.
# The device is the first paired iPhone unless DEVICE=<udid> is given.

BUNDLE_ID := dev.esse.pendant
DERIVED := .derived
APP := $(DERIVED)/Build/Products/Debug-iphoneos/Pendant.app
# Build number: the commits on the branch, so each install carries its own and points to a commit.
BUILD_NUMBER := $(shell git rev-list --count HEAD 2>/dev/null || echo 1)
SOURCES := Pendant Shared PendantWidgets PendantKit/Sources PendantKit/Tests PendantKit/Package.swift
DEVICE ?= $(shell xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null | \
	python3 -I -c "import json,sys; d=json.load(sys.stdin)['result']['devices']; \
	print(next((x['hardwareProperties']['udid'] for x in d if x['hardwareProperties'].get('reality')=='physical' \
	and x['connectionProperties'].get('pairingState')=='paired' and x['connectionProperties'].get('tunnelState')!='unavailable'),''))" 2>/dev/null)

.DEFAULT_GOAL := help
.PHONY: help project build install run test lint format check strings credentials logs devices clean \
	sim sim-build sim-pendant screens readme-images icon reading

help: ## List the commands
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'

project: Local.xcconfig ## Generate Pendant.xcodeproj from project.yml
	xcodegen generate -q

Local.xcconfig:
	cp Local.xcconfig.example Local.xcconfig
	@echo "Set DEVELOPMENT_TEAM in app/Local.xcconfig and run again." && exit 1

build: project ## Build and sign for the connected iPhone
	@test -n "$(DEVICE)" || (echo "No iPhone connected" && exit 1)
	xcodebuild -project Pendant.xcodeproj -scheme Pendant -destination 'id=$(DEVICE)' \
		-derivedDataPath $(DERIVED) -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) -quiet build
	python3 ../scripts/catalogs.py sync $(DERIVED)

install: build ## Install on the iPhone; refuses while the app reads the pendant's memory, unless FORCE=1
	@$(MAKE) --no-print-directory reading
	xcrun devicectl device install app --device $(DEVICE) $(APP)

run: install ## Install and launch on the iPhone
	xcrun devicectl device process launch --device $(DEVICE) $(BUNDLE_ID)

# An install restarts the app, and the pendant frees what it streams: a memory read in flight
# then streams into nothing (22 minutes of audio on 1 December 2026). The app's offline manifest
# names the read in progress in `readingFrom`. Checked after the build, right before the
# install. Without the manifest (the app not installed yet, the iPhone unreachable) it refuses
# too, since it cannot tell.
OFFLINE_MANIFEST := Library/Application Support/offline/manifest.json
FORCE ?=

reading: ## Fail while the app on the iPhone is reading the pendant's memory (FORCE=1 skips)
	@if [ -n "$(FORCE)" ]; then echo "FORCE=1: not checking for a memory read."; exit 0; fi; \
	test -n "$(DEVICE)" || { echo "No iPhone connected"; exit 1; }; \
	tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	if ! xcrun devicectl device copy from --device $(DEVICE) --domain-type appDataContainer \
		--domain-identifier $(BUNDLE_ID) --source "$(OFFLINE_MANIFEST)" \
		--destination "$$tmp/manifest.json" >/dev/null 2>&1; then \
		echo "Can't read the app's offline manifest from the iPhone (not installed yet, or"; \
		echo "unreachable), so can't tell whether it is reading the pendant. FORCE=1 to go on."; \
		exit 1; \
	fi; \
	python3 -I -c "import json,sys; r=json.load(open(sys.argv[1])).get('readingFrom'); \
		r is None or sys.exit('The app is reading the pendant memory (from packet %s): installing' \
		' now loses the rest of the read. Wait for it to end, or FORCE=1.' % r)" "$$tmp/manifest.json"

test: ## Test the PendantKit package, no iPhone needed
	cd PendantKit && swift test

lint: ## Check the formatting, the prose language and the Italian of the catalogs (docs/CONVENTIONS.md#language)
	swift format lint --strict -r $(SOURCES)
	cd .. && python3 scripts/check-prose.py
	python3 ../scripts/catalogs.py check

format: ## Format the Swift code
	swift format -i -r $(SOURCES)

check: lint test build ## Full round: formatting, tests, build for the iPhone

# Xcode updates the String Catalogs after every build; here `build` and `sim` do it, and this
# target does it without an iPhone.
strings: project ## Build without signing, bring the catalogs in step with the code, check the Italian
	xcodebuild -project Pendant.xcodeproj -scheme Pendant -destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED) -quiet build CODE_SIGNING_ALLOWED=NO
	python3 ../scripts/catalogs.py sync $(DERIVED)
	python3 ../scripts/catalogs.py check

SERVER_WS ?=

credentials: ## Put the server URL and token in the app's keychain: SERVER_WS=<url> TOKEN_FILE=<token file>
	@test -n "$(DEVICE)" || (echo "No iPhone connected" && exit 1)
	@test -n "$(SERVER_WS)" || (echo "Needs SERVER_WS=wss://<server>/api/audio-stream/ws" && exit 1)
	@test -f "$(TOKEN_FILE)" || (echo "Needs TOKEN_FILE=<token file>" && exit 1)
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
		python3 -I -c "import json,sys; print(json.dumps({'url': sys.argv[1], 'token': open(sys.argv[2]).read().strip()}))" \
			"$(SERVER_WS)" "$(TOKEN_FILE)" > "$$tmp/bootstrap.json" && \
		xcrun devicectl device copy to --device $(DEVICE) --domain-type appDataContainer \
			--domain-identifier $(BUNDLE_ID) --source "$$tmp/bootstrap.json" \
			--destination Documents/bootstrap.json >/dev/null && \
		echo "Credentials copied: the app moves them to the keychain at its next launch."

logs: ## Copy the app's log and probe files from the iPhone to app/.logs
	@test -n "$(DEVICE)" || (echo "No iPhone connected" && exit 1)
	mkdir -p .logs
	xcrun devicectl device copy from --device $(DEVICE) --domain-type appDataContainer \
		--domain-identifier $(BUNDLE_ID) --source Documents --destination .logs

devices: ## List the devices Xcode sees
	xcrun devicectl list devices

SIMULATOR ?= iPhone 18 Pro
SIM_ID = $(shell xcrun simctl list devices available -j | python3 -I -c "import json,sys; \
	d=[x for r in json.load(sys.stdin)['devices'].values() for x in r if x['name']=='$(SIMULATOR)']; \
	print(d[0]['udid'] if d else '')")
SIM_APP := $(DERIVED)/sim/Build/Products/Debug-iphonesimulator/Pendant.app
SCENES ?= $(shell sed -n 's/^  case [a-zA-Z]* = "\(.*\)"/\1/p; s/^  case \([a-z]*\)$$/\1/p' Pendant/Demo.swift)
# LANG=en or LANG=it launches the app in that language, with the region that goes with it (24-hour
# clock in Italian, 12-hour in English); any other LANG, as the shell's own, leaves the
# simulator's. The screenshots of a language carry it in their name.
SIM_LANG := $(filter en it,$(LANG))
SIM_LOCALE := $(if $(filter it,$(SIM_LANG)),it_IT,en_US)
LANG_ARGS := $(if $(SIM_LANG),-AppleLanguages "($(SIM_LANG))" -AppleLocale $(SIM_LOCALE))

sim-build: project
	@test -n "$(SIM_ID)" || (echo "No simulator $(SIMULATOR)" && exit 1)
	xcodebuild -project Pendant.xcodeproj -scheme Pendant -destination 'id=$(SIM_ID)' \
		-derivedDataPath $(DERIVED)/sim CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) -quiet build
	python3 ../scripts/catalogs.py sync $(DERIVED)/sim
	xcrun simctl boot $(SIM_ID) 2>/dev/null || true
	xcrun simctl bootstatus $(SIM_ID) -b >/dev/null

sim: sim-build ## Build for the simulator and launch a demo scene: SCENE=home.rec THEME=casio.orange LANG=en
	xcrun simctl install $(SIM_ID) $(SIM_APP)
	xcrun simctl launch --terminate-running-process $(SIM_ID) $(BUNDLE_ID) -demo $(or $(SCENE),home.rec) \
		$(if $(THEME),-theme $(THEME)) $(LANG_ARGS)

# The simulated pendant (docs/features/simulated-pendant.md): a scenario played in the simulator
# against a real server. Runs, and the generated sample audio, go to app/.simulation.
SIM_RUNS := .simulation
SAMPLE_AUDIO := $(SIM_RUNS)/sample.ogg
SCENARIO ?= Simulation/outage.json
AUDIO ?= $(SAMPLE_AUDIO)

$(SAMPLE_AUDIO): Simulation/simulate.py
	python3 -I Simulation/simulate.py audio $@

sim-pendant: sim-build $(filter $(SAMPLE_AUDIO),$(AUDIO)) ## Play a scenario with a simulated pendant: SERVER_WS=<url> TOKEN_FILE=<file> [SCENARIO=<json> AUDIO=<ogg> KEEP=1]
	@test -n "$(SERVER_WS)" || (echo "Needs SERVER_WS=wss://<server>/api/audio-stream/ws" && exit 1)
	@test -f "$(TOKEN_FILE)" || (echo "Needs TOKEN_FILE=<token file>" && exit 1)
	@test -f "$(SCENARIO)" || (echo "No scenario $(SCENARIO)" && exit 1)
	@test -f "$(AUDIO)" || (echo "No audio $(AUDIO)" && exit 1)
	@# A fresh install each run, so a run starts from nothing left by the last; KEEP=1 keeps it.
	$(if $(KEEP),,xcrun simctl uninstall $(SIM_ID) $(BUNDLE_ID))
	xcrun simctl install $(SIM_ID) $(SIM_APP)
	@python3 -I Simulation/simulate.py run --sim $(SIM_ID) --bundle $(BUNDLE_ID) \
		--server "$(SERVER_WS)" --token-file "$(TOKEN_FILE)" --scenario "$(SCENARIO)" \
		--audio "$(AUDIO)" --out $(SIM_RUNS)/runs

SHOTS ?= .screens
# A scene still launching shoots a blank screen, a PNG under this size in bytes: it is taken again.
BLANK_SHOT := 60000

screens: sim ## Screenshots of every demo scene in app/.screens, light and dark: LANG=en THEME=casio.orange
	mkdir -p $(SHOTS)
	xcrun simctl status_bar $(SIM_ID) override --time 17:42 --batteryState charged --batteryLevel 100 \
		--dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4
	@for mode in light dark; do \
		xcrun simctl ui $(SIM_ID) appearance $$mode; \
		for scene in $(SCENES); do \
			xcrun simctl launch --terminate-running-process $(SIM_ID) $(BUNDLE_ID) -demo $$scene \
				$(if $(THEME),-theme $(THEME)) $(LANG_ARGS) >/dev/null; \
			shot=$(SHOTS)/$$scene.$$mode$(if $(SIM_LANG),.$(SIM_LANG)).png; \
			for try in 1 2 3; do \
				sleep 2.5; \
				xcrun simctl io $(SIM_ID) screenshot $$shot >/dev/null 2>&1; \
				test $$(stat -f%z $$shot) -gt $(BLANK_SHOT) && break; \
			done; \
		done; \
	done
	xcrun simctl ui $(SIM_ID) appearance light
	@echo "Screenshots in app/$(SHOTS)"

# The scenes the README shows, in the order of its gallery, and the theme they wear. They are
# shrunk to half the simulator's 3x size, still sharp at the width GitHub shows them.
README_SCENES := home.rec today transcript ob.welcome home.offline page.controls
README_THEME := casio.orange

readme-images: ## The README's screenshots in docs/images, both languages and appearances
	@for lang in en it; do \
		$(MAKE) --no-print-directory screens LANG=$$lang THEME=$(README_THEME) \
			SCENES="$(README_SCENES)" SHOTS=../docs/images || exit 1; \
	done
	sips --resampleWidth 603 $(foreach s,$(README_SCENES),../docs/images/$(s).*.png) >/dev/null

ICONSET := Pendant/Resources/Assets.xcassets/AppIcon.appiconset

icon: ## Regenerate the icon PNGs, the app's and the README's, from the SVGs in Icon/ (needs rsvg-convert, brew install librsvg)
	rsvg-convert -w 1024 -h 1024 --background-color '#d6d7d3' Icon/pendant-light.svg -o $(ICONSET)/icon-light.png
	rsvg-convert -w 1024 -h 1024 --background-color '#0e0f12' Icon/pendant-dark.svg -o $(ICONSET)/icon-dark.png
	rsvg-convert -w 1024 -h 1024 Icon/pendant-tinted.svg -o $(ICONSET)/icon-tinted.png
	@# The README's icon, with the corners iOS gives it.
	@for mode in light dark; do \
		sed -e 's|\(<svg [^>]*>\)|\1<clipPath id="corner"><rect width="1024" height="1024" rx="229"/></clipPath><g clip-path="url(#corner)">|' \
			-e 's|</svg>|</g></svg>|' Icon/pendant-$$mode.svg | rsvg-convert -w 256 -h 256 -o ../docs/images/icon.$$mode.png; \
	done

clean: ## Remove the build and the generated project
	rm -rf $(DERIVED) Pendant.xcodeproj
