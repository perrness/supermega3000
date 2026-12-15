APP = .build/Agent Workspace.app/Contents
TEST_PLUGINS = $(wildcard $(shell xcode-select -p)/usr/lib/swift/host/plugins/testing)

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
	swift test --disable-xctest $(if $(TEST_PLUGINS),-Xswiftc -plugin-path -Xswiftc "$(TEST_PLUGINS)")
