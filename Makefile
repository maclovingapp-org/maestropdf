# Maestro PDF
#   make bridge       Rust engine → Frameworks/MaestroCore.xcframework + Swift bindings (release)
#   make project      regenerate MaestroPDF.xcodeproj from project.yml (XcodeGen)
#   make build        Debug build
#   make run          build and launch
#   make test         Rust bridge tests + app unit tests
#   make screenshots  capture the main screens (light and dark) into Screenshots/after

SHELL := /bin/bash
PROJECT := MaestroPDF.xcodeproj
DERIVED := build/DerivedData
DEST := -destination 'platform=macOS,arch=arm64'
XCB := xcodebuild -project $(PROJECT) -scheme MaestroPDF -derivedDataPath $(DERIVED) $(DEST) -allowProvisioningUpdates -quiet
DEBUG_APP := $(DERIVED)/Build/Products/Debug/Maestro PDF.app

.PHONY: bridge project build run test screenshots clean

bridge:
	Scripts/build-bridge.sh release

project:
	xcodegen generate

build: project
	$(XCB) -configuration Debug build

run: build
	open "$(DEBUG_APP)"

test: project
	cargo test -p maestro-core
	$(XCB) -configuration Debug test

screenshots: build
	Scripts/screenshots.sh "$(DEBUG_APP)"

clean:
	rm -rf build Frameworks/MaestroCore.xcframework MaestroPDF/Bridge/Generated
