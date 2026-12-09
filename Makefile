# Builds are identical to pressing Build in Xcode: plain xcodebuild against
# the shared scheme, default derived data, automatic signing — no overrides.

SCHEME := DeXeF
CONFIGURATION := Debug

.PHONY: all icons macos ios screenshots clean

all: macos

# Regenerates the icon artwork: the layered app icon (DeXeF/AppIcon.icon), its
# image stack for visionOS and the document icon images. The generated files
# are committed, so this is only needed after changing the icon design —
# builds never depend on it (nor does Xcode's).
icons:
	swift Scripts/GenerateAppIcon.swift
	swift Scripts/GenerateBlueprintIcons.swift

macos:
	xcodebuild build -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'platform=macOS'

ios:
	xcodebuild build -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS Simulator'

# Captures the screenshots README.md shows, light and dark, on iPhone, iPad
# and Mac, into docs/screenshots: see Scripts/screenshots.sh. The Mac shots
# take the screen for a few seconds each.
screenshots:
	Scripts/screenshots.sh --install

clean:
	xcodebuild clean -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'platform=macOS'
	xcodebuild clean -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS Simulator'
