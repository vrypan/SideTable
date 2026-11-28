PROJECT = Sidetable.xcodeproj
SCHEME = Sidetable
APP = build/Build/Products/Debug/SideTable.app
XCODE = xcodebuild -project $(PROJECT) -scheme $(SCHEME) -derivedDataPath build -destination 'platform=macOS' CODE_SIGN_IDENTITY=-

.PHONY: build run preview test-core test-app test-ui test-tools check generate release update-key dmg notarize appcast github-draft

build:
	$(XCODE) -configuration Debug build

# `open` only activates a copy that is already running, such as an installed
# release, so quit any running copy first and launch the fresh build by path.
run: build
	@if pgrep -xq SideTable; then \
		echo "Quitting the running SideTable…"; \
		osascript -e 'tell application id "chat.sidetable.mac" to quit' >/dev/null 2>&1 || true; \
		for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do pgrep -xq SideTable || break; sleep 0.5; done; \
		if pgrep -xq SideTable; then echo "SideTable is still running. Quit it, then run 'make run' again." >&2; exit 1; fi; \
	fi
	open "$(APP)"

preview: build
	open -n "$(APP)" --args --preview

test-core:
	swift test --package-path Packages/ApronCore

test-app:
	$(XCODE) -only-testing:SidetableTests test

test-ui:
	$(XCODE) -only-testing:SidetableUITests -test-timeouts-enabled YES -default-test-execution-time-allowance 30 -maximum-test-execution-time-allowance 60 test

test-tools:
	/usr/bin/python3 -m unittest discover -s tests -p 'test_*.py'

check: test-tools test-core build

generate:
	xcodegen generate

release: export VERSION := $(VERSION)
release:
	/usr/bin/python3 scripts/release.py

update-key dmg notarize appcast github-draft:
	/usr/bin/python3 scripts/distribute.py $@
