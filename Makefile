BUNDLE = .build/supermega3000.app
APP = $(BUNDLE)/Contents
DEVELOPER_DIR ?= $(shell xcode-select -p)
TEST_PLUGINS = $(wildcard $(DEVELOPER_DIR)/usr/lib/swift/host/plugins/testing)
TEST_FRAMEWORKS = $(DEVELOPER_DIR)/Library/Developer/Frameworks
TEST_FLAGS = $(if $(TEST_PLUGINS),-Xswiftc -plugin-path -Xswiftc "$(TEST_PLUGINS)")
# Some Command Line Tools releases ship Testing as a framework but omit the Foundation overlay module.
ifneq ($(wildcard $(TEST_FRAMEWORKS)/Testing.framework),)
TEST_FLAGS += -Xswiftc -F"$(TEST_FRAMEWORKS)" -Xlinker -rpath -Xlinker "$(TEST_FRAMEWORKS)"
# Swift 6.3's Testing framework loads its interop library when the test bundle opens.
TEST_LIBRARIES = $(DEVELOPER_DIR)/Library/Developer/usr/lib
ifneq ($(wildcard $(TEST_LIBRARIES)/lib_TestingInterop.dylib),)
TEST_FLAGS += -Xlinker -rpath -Xlinker "$(TEST_LIBRARIES)"
endif
ifeq ($(wildcard $(TEST_FRAMEWORKS)/_Testing_Foundation.framework/Modules/*),)
TEST_FLAGS += -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
endif
endif

SWIFT_FORMAT_FLAGS = --configuration .swift-format --parallel --recursive
SWIFT_FORMAT_PATHS = Package.swift Sources Tests Support

.PHONY: app run test lint format verify release
app:
	swift build --disable-keychain --product AgentWorkspace
	mkdir -p "$(APP)/MacOS" "$(APP)/Resources"
	# Replace the executable atomically so macOS doesn't reuse a prior build's signature.
	install -S -m 755 .build/debug/AgentWorkspace "$(APP)/MacOS/AgentWorkspace"
	cp Support/Info.plist "$(APP)/"
	# SwiftPM resources can be read-only. Sync the generated bundle on rebuilds.
	/bin/bash Support/copy-resources.sh .build/debug "$(APP)"
	/bin/bash Support/copy-licenses.sh .build "$(APP)/Resources"
	codesign --force --sign - "$(BUNDLE)"
	# Refresh the cached macOS icon after incremental builds.
	touch "$(BUNDLE)"

run: app
	open "$(BUNDLE)"

test:
	swift test --disable-keychain --disable-xctest $(TEST_FLAGS) $(TEST_OPTIONS)

lint:
	swift format lint --strict $(SWIFT_FORMAT_FLAGS) $(SWIFT_FORMAT_PATHS)

format:
	swift format format --in-place $(SWIFT_FORMAT_FLAGS) $(SWIFT_FORMAT_PATHS)

verify: lint
	$(MAKE) test TEST_OPTIONS='--no-parallel --force-resolved-versions'
	python3 Support/test-release-plan.py

release:
	/bin/bash Support/package-release.sh "$(VERSION)"
