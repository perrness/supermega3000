BUNDLE = .build/supermega3000.app
APP = $(BUNDLE)/Contents
DEVELOPER_DIR ?= $(shell xcode-select -p)
TEST_PLUGINS = $(wildcard $(DEVELOPER_DIR)/usr/lib/swift/host/plugins/testing)
TEST_FRAMEWORKS = $(DEVELOPER_DIR)/Library/Developer/Frameworks
TEST_FLAGS = $(if $(TEST_PLUGINS),-Xswiftc -plugin-path -Xswiftc "$(TEST_PLUGINS)")
# Some Command Line Tools releases ship Testing as a framework but omit the Foundation overlay module.
ifneq ($(wildcard $(TEST_FRAMEWORKS)/Testing.framework),)
TEST_FLAGS += -Xswiftc -F"$(TEST_FRAMEWORKS)" -Xlinker -rpath -Xlinker "$(TEST_FRAMEWORKS)"
ifeq ($(wildcard $(TEST_FRAMEWORKS)/_Testing_Foundation.framework/Modules/*),)
TEST_FLAGS += -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
endif
endif

.PHONY: app run test verify release
app:
	swift build --disable-keychain --product AgentWorkspace
	mkdir -p "$(APP)/MacOS" "$(APP)/Resources"
	# Replace the executable atomically so macOS doesn't reuse a prior build's signature.
	install -S -m 755 .build/debug/AgentWorkspace "$(APP)/MacOS/AgentWorkspace"
	cp Support/Info.plist "$(APP)/"
	# SwiftPM resources can be read-only. Sync the generated bundle on rebuilds.
	rsync -a --delete Sources/AgentWorkspace/Resources/ .build/debug/GhosttyKit_GhosttyTerminal.bundle \
		.build/artifacts/libghostty-spm/libghostty/GhosttyKit.xcframework/macos-*/Headers/Licenses "$(APP)/Resources/"
	install -m 644 .build/checkouts/DisplayLink/LICENSE "$(APP)/Resources/Licenses/DisplayLink.txt"
	for parser in tree-sitter tree-sitter-java tree-sitter-kotlin tree-sitter-c-sharp; do \
		install -m 644 ".build/checkouts/$$parser/LICENSE" "$(APP)/Resources/Licenses/$$parser.txt" || exit; \
	done
	install -m 644 .build/checkouts/tree-sitter/lib/src/unicode/LICENSE "$(APP)/Resources/Licenses/tree-sitter-icu.txt"
	codesign --force --sign - "$(BUNDLE)"
	# Refresh the cached macOS icon after incremental builds.
	touch "$(BUNDLE)"

run: app
	open "$(BUNDLE)"

test:
	swift test --disable-keychain --disable-xctest $(TEST_FLAGS) $(TEST_OPTIONS)

verify:
	$(MAKE) test TEST_OPTIONS='--no-parallel --force-resolved-versions'
	python3 Support/test-release-plan.py

release:
	/bin/bash Support/package-release.sh "$(VERSION)"
