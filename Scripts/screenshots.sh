#!/bin/zsh
# Regenerates DeXeF's screenshots, light and dark, on the iPhone and the Mac.
#
#   Scripts/screenshots.sh [-o <folder>] [--no-build] [--install] [iphone] [macos]
#
# Each run builds the app and captures every shot below in both appearances.
# Every shot is of the bundled demo drawing, DeXeF/Resources/DemoEntities.dxf,
# fitted to the window, so two runs give the same pictures. With --install the
# images go into docs/screenshots/ as AVIF, where README.md (DeXeF's web page)
# shows them. Scripts/screenshots/kit.sh has the rest: the options, where
# files go, and what the Mac shots need. `make screenshots` runs it with
# --install.
#
# DeXeF-iPad.avif in docs/screenshots is still made by hand, and has no dark
# version: it is in landscape, and nothing turns a simulator without a window
# in Xcode 27 (simctl cannot, and iPadOS ignores an app's own request). It is
# the iPad shot the website had. When something can turn it, add "ipad" here
# with IPAD="iPad Pro 13-inch (M5)" (2064x2752, the App Store's iPad size) and
# the iPhone shot's arguments; kit_frame already frames a landscape capture.
set -euo pipefail
cd "${0:A:h}/.."

APP=DeXeF
PLATFORMS=(iphone macos)
source Scripts/screenshots/kit.sh
kit_start "$@"

APPEARANCES=(light dark)
BUNDLE_ID=com.twarge.app.dexef
DERIVED=build/ScreenshotsDerivedData
IPHONE="iPhone 17 Pro"                    # 1206x2622, the App Store's 6.3-inch size
DEMO=DeXeF/Resources/DemoEntities.dxf

# shot name : layer sidebar : window size in points, on the Mac. An empty name
# is the main shot. The names are the ones README.md shows.
MAC_SHOTS=(":NO:660x680" "Detail:YES:820x700")

# Whether a capture is blank but for the status bar, as kit_settle judges it.
blank() {
    (( $(magick "$1" -gravity south -crop 100%x88%+0+0 +repage -format '%[fx:standard_deviation < 0.01]' info:) ))
}

# The arguments are described in DeXeF/App/ScreenshotMode.swift. The iPhone
# opens the demo itself, from the document browser; the Mac is handed the
# file, as Finder would, so the window is titled with its name.
if kit_wants iphone; then
    if (( KIT_BUILD )); then
        kit_step "Building for the iOS Simulator"
        xcodebuild -project DeXeF.xcodeproj -scheme DeXeF -configuration Debug \
            -destination 'generic/platform=iOS Simulator' -derivedDataPath $DERIVED -quiet build
    fi
    kit_step "Preparing $APP Screenshots ($IPHONE)"
    udid=$(kit_sim "$IPHONE")
    kit_sim_install $udid $DERIVED/Build/Products/Debug-iphonesimulator/DeXeF.app
    # Each shot starts as a first launch does, from the document browser:
    # iOS would otherwise reopen the last document itself, and the app then
    # open it a second time. The browser takes a few seconds to come up
    # before the app can pick the demo in it, so the capture waits longer
    # than the kit's 2 s before it looks for a still screen. The app notes
    # in tmp/ when the document is on screen. The simulator's Files service,
    # which the browser works through, now and then stalls on a launch,
    # leaving the browser or a blank window; a capture made before the note
    # is of that, and is made again.
    data=$(kit_sim_data $udid $BUNDLE_ID)
    shown=$data/tmp/ScreenshotDocumentShown
    for look in $APPEARANCES; do
        # Switched with the app closed, and given time to finish redrawing:
        # an app launched straight after the switch can stay black.
        xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
        kit_sim_appearance $udid $look
        sleep 3
        out=$(kit_name iPhone "" $look)
        for attempt in 1 2 3; do
            kit_step "iPhone $look"
            xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
            rm -rf "$data/Library/Saved Application State" "$shown"
            KIT_SETTLE_DELAY=8 kit_sim_shot $udid $BUNDLE_ID "$out" "$IPHONE" -- \
                -ScreenshotMode YES -ScreenshotDemo YES -preferences.showsHUD YES
            [[ -f $shown && $shown -ot $KIT_OUT/capture/$out ]] && ! blank "$KIT_OUT/capture/$out" && break
            (( attempt < 3 )) || kit_fail "the demo never opened on the iPhone: see ${KIT_OUT:t}/capture/$out"
            kit_warn "the demo had not opened when $out was captured; trying again"
        done
    done
    xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
    kit_sim_appearance $udid light
    xcrun simctl shutdown $udid 2>/dev/null || true
fi

if kit_wants macos; then
    if (( KIT_BUILD )); then
        kit_step "Building for macOS"
        xcodebuild -project DeXeF.xcodeproj -scheme DeXeF -configuration Debug -destination platform=macOS \
            -derivedDataPath $DERIVED CODE_SIGNING_ALLOWED=NO -quiet build
    fi
    mkdir -p "$KIT_WORK/demo"
    cp $DEMO "$KIT_WORK/demo/"
    app=$(kit_mac_copy $DERIVED/Build/Products/Debug/DeXeF.app $BUNDLE_ID.screenshots)
    for look in $APPEARANCES; do
        for entry in $MAC_SHOTS; do
            IFS=: read -r name sidebar size <<< "$entry"
            kit_step "macOS $look ${name:-main}"
            kit_mac_shot "$app" "$(kit_name macOS "$name" $look)" --open "$KIT_WORK/demo/${DEMO:t}" -- \
                -ScreenshotMode YES -ShowLayerSidebar $sidebar -ScreenshotWindow $size -preferences.theme $look
        done
    done
    # The copy claims DXF files, as DeXeF does: take it out of Launch Services
    # so that Finder never offers it for them.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -u "$app" 2>/dev/null || true
fi

kit_finish
