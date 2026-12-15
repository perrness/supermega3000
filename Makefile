APP = .build/Agent Workspace.app/Contents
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
	cp .build/debug/AgentWorkspace "$(APP)/MacOS/"
	cp Support/Info.plist "$(APP)/"
	cp -R Sources/AgentWorkspace/Resources/. "$(APP)/Resources/"

run: app
	open ".build/Agent Workspace.app"

test:
	swift test --disable-xctest $(TEST_FLAGS)
