#!/bin/zsh
# Regenerates DeXeF's screenshots, light and dark, on the iPhone, the iPad and
# the Mac.
#
#   Scripts/screenshots.sh [-o <folder>] [--no-build] [--install] [iphone] [ipad] [macos]
#
# Each run builds the app and captures every shot below in both appearances.
# Every shot is of the bundled demo drawing, DeXeF/Resources/DemoEntities.dxf,
# fitted to the window, so two runs give the same pictures. With --install the
# images go into docs/screenshots/ as AVIF, where README.md (DeXeF's web page)
# shows them. Scripts/screenshots/kit.sh has the rest: the options, where
# files go, and what the Mac shots need. `make screenshots` runs it with
# --install.
set -euo pipefail
cd "${0:A:h}/.."

APP=DeXeF
PLATFORMS=(iphone ipad macos)
source Scripts/screenshots/kit.sh
kit_start "$@"

APPEARANCES=(light dark)
BUNDLE_ID=com.twarge.app.dexef
DERIVED=build/ScreenshotsDerivedData
IPHONE="iPhone 17 Pro"                    # 1206x2622, the App Store's 6.3-inch size
IPAD="iPad Pro 13-inch (M5)"              # 2064x2752, the App Store's 13-inch size
DEMO=DeXeF/Resources/DemoEntities.dxf

# An iPad shows the date beside the time, so its status bar is pinned to this
# moment, not just to 9:41, or its shot would change every day.
IPAD_MOMENT=2026-01-13T09:41:00

# shot name : layer sidebar : window size in points, on the Mac. An empty name
# is the main shot. The names are the ones README.md shows.
MAC_SHOTS=(":NO:660x680" "Detail:YES:820x700")

# Whether a capture is blank but for the status bar, as kit_settle judges it.
blank() {
    (( $(magick "$1" -gravity south -crop 100%x88%+0+0 +repage -format '%[fx:standard_deviation < 0.01]' info:) ))
}

# sim_shots <platform> <device type> <launch arguments>: the demo on that
# simulator, in each appearance, as <APP>-<platform>[-dark].png.
#
# Each shot starts as a first launch does, from the document browser: iOS
# would otherwise reopen the last document itself, and the app then open it a
# second time. The browser takes a few seconds to come up before the app can
# pick the demo in it, so the capture waits longer than the kit's 2 s before
# it looks for a still screen. The app notes in tmp/ when the document is on
# screen. The simulator's Files service, which the browser works through, now
# and then stalls on a launch, leaving the browser or a blank window; a
# capture made before the note is of that, and is made again.
sim_shots() {
    local platform=$1 type=$2; shift 2
    local udid data shown look out attempt moment
    kit_step "Preparing $APP Screenshots ($type)"
    udid=$(kit_sim "$type")
    if [[ $type == iPad* ]]; then
        # simctl takes only this spelling: fractional seconds, and the Mac's
        # zone on that date with a colon in it.
        moment=$(date -j -f %Y-%m-%dT%H:%M:%S $IPAD_MOMENT +%Y-%m-%dT%H:%M:%S.000%z | sed -E 's/([0-9]{2})$/:\1/')
        xcrun simctl status_bar $udid override --time $moment
    fi
    kit_sim_install $udid $DERIVED/Build/Products/Debug-iphonesimulator/DeXeF.app
    data=$(kit_sim_data $udid $BUNDLE_ID)
    shown=$data/tmp/ScreenshotDocumentShown
    for look in $APPEARANCES; do
        # Switched with the app closed, and given time to finish redrawing:
        # an app launched straight after the switch can stay black.
        xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
        kit_sim_appearance $udid $look
        sleep 3
        out=$(kit_name $platform "" $look)
        for attempt in 1 2 3; do
            kit_step "$platform $look"
            xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
            rm -rf "$data/Library/Saved Application State" "$shown"
            KIT_SETTLE_DELAY=8 kit_sim_shot $udid $BUNDLE_ID "$out" "$type" -- "$@"
            [[ -f $shown && $shown -ot $KIT_OUT/capture/$out ]] && ! blank "$KIT_OUT/capture/$out" && break
            (( attempt < 3 )) || kit_fail "the demo never opened on the $platform: see ${KIT_OUT:t}/capture/$out"
            kit_warn "the demo had not opened when $out was captured; trying again"
        done
    done
    xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
    kit_sim_appearance $udid light
    xcrun simctl shutdown $udid 2>/dev/null || true
}

# The arguments are described in DeXeF/App/ScreenshotMode.swift. The iPhone
# and the iPad open the demo themselves, from the document browser; the Mac
# is handed the file, as Finder would, so the window is titled with its name.
if (kit_wants iphone || kit_wants ipad) && (( KIT_BUILD )); then
    kit_step "Building for the iOS Simulator"
    xcodebuild -project DeXeF.xcodeproj -scheme DeXeF -configuration Debug \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath $DERIVED -quiet build
fi
if kit_wants iphone; then
    sim_shots iPhone "$IPHONE" -ScreenshotMode YES -ScreenshotDemo YES -preferences.showsHUD YES
fi
if kit_wants ipad; then
    # With the layer sidebar beside the drawing, which the iPhone, one column
    # at a time, cannot show.
    sim_shots iPad "$IPAD" -ScreenshotMode YES -ScreenshotDemo YES -preferences.showsHUD YES -ShowLayerSidebar YES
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
