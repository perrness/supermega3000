BUNDLE = .build/Agent Workspace.app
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

.PHONY: app run test
app:
	swift build --product AgentWorkspace
	mkdir -p "$(APP)/MacOS" "$(APP)/Resources"
	# Replace the executable atomically so macOS doesn't reuse a prior build's signature.
	install -S -m 755 .build/debug/AgentWorkspace "$(APP)/MacOS/AgentWorkspace"
	cp Support/Info.plist "$(APP)/"
	cp -R Sources/AgentWorkspace/Resources/. "$(APP)/Resources/"
	codesign --force --sign - "$(BUNDLE)"

run: app
	open "$(BUNDLE)"

test:
	swift test --disable-xctest $(TEST_FLAGS)
