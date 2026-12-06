APP = build/NoBorder.app

all: app

build/AppIcon.icns: app/make-icon.swift
	mkdir -p build
	swift app/make-icon.swift $@

app: build/AppIcon.icns
	cd app && swift build -c release
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp app/Info.plist $(APP)/Contents/Info.plist
	cp app/.build/release/NoBorder $(APP)/Contents/MacOS/NoBorder
	cp build/AppIcon.icns $(APP)/Contents/Resources/
	codesign --force --sign - --entitlements app/Entitlements.plist $(APP)

# Development binaries, driven by the shell tests: noborder-probe (the native engine by hand,
# tests/probe.sh), noborder-tool (the agent rendezvous client, tests/agent.sh, blobagent.sh,
# blobops.sh), noborder-e2e (the whole app stack scoped to one window, tests/focus.sh). All need
# the debugger entitlement to open a task port.
probe:
	cd app && swift build
	mkdir -p build
	cp app/.build/debug/noborder-probe build/noborder-probe
	codesign --force --sign - --entitlements app/Entitlements.probe.plist build/noborder-probe
	cp app/.build/debug/noborder-tool build/noborder-tool
	codesign --force --sign - --entitlements app/Entitlements.probe.plist build/noborder-tool
	cp app/.build/debug/noborder-e2e build/noborder-e2e
	codesign --force --sign - --entitlements app/Entitlements.probe.plist build/noborder-e2e

release: app
	rm -f build/NoBorder.zip
	ditto -c -k --keepParent $(APP) build/NoBorder.zip

install: app
	rm -rf /Applications/NoBorder.app
	cp -R $(APP) /Applications/

test:
	zsh tests/no-noborder.sh
	cd app && swift test
	$(MAKE) testtools probe
	tests/timerwake.sh
	tests/probe.sh
	tests/engine.sh
	tests/agent.sh
	tests/blobagent.sh
	tests/silence.sh
	tests/focus.sh

testtools: tests/hostapp tests/winpixels tests/pxband tests/wbounds tests/plainrunloop tests/rimprofile tests/btnpixels

tests/hostapp: tests/hostapp.swift
	swiftc -O -o $@ $<

tests/winpixels: tests/winpixels.c
	clang -O2 -Wall -o $@ $< -framework CoreGraphics -framework ImageIO -framework CoreFoundation

# Strip comparison across a window's edge: the outline check (tests/e2e.sh).
tests/pxband: tests/pxband.c
	clang -O2 -Wall -o $@ $< -framework CoreGraphics -framework ImageIO -framework CoreFoundation

# A window's rectangle, to place that strip.
tests/wbounds: tests/wbounds.m
	clang -O2 -Wall -fobjc-arc -o $@ $< -framework AppKit -framework CoreGraphics

# A window capture's outline rims and shadow, read across its left edge: the outline check (tests/outline.sh).
tests/rimprofile: tests/rimprofile.swift
	swiftc -O -o $@ $<

# A window capture's standard buttons, counted in pixels: the buttons check (tests/buttons.sh).
tests/btnpixels: tests/btnpixels.swift
	swiftc -O -o $@ $<

# A main run loop with no AppKit: the target the native engine must refuse.
tests/plainrunloop: tests/plainrunloop.swift
	swiftc -O -o $@ $<

# Windowless regression target for receive handback and default-mode timer wakes.
tests/timerloop: tests/timerloop.swift
	swiftc -O -o $@ $<

# The pause benchmark: the app's own measure of how long each engine stops its main loop.
bench: testtools probe
	tests/pausebench.sh

clean:
	rm -rf build app/.build tests/hostapp tests/winpixels tests/pxband tests/wbounds tests/plainrunloop tests/timerloop

.PHONY: all app probe release install test testtools bench clean
