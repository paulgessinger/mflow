set shell := ["bash", "-euo", "pipefail", "-c"]

install_dir := "/Applications"
cli_dir := env("HOME") / ".local/bin"

alias g := generate
alias o := open

generate:
    xcodegen generate

open: generate
    open MFlow.xcodeproj

# Build the iOS app and run it in the Simulator on the newest iOS that has this device.
ios device="iPhone 18 Pro": generate
    #!/usr/bin/env bash
    set -euo pipefail
    udid=$(xcrun simctl list devices available -j | python3 -c '
    import json, re, sys
    name = sys.argv[1]
    found = [(tuple(map(int, re.findall(r"\d+", runtime.split("iOS-")[1])[:2])), device["udid"])
             for runtime, devices in json.load(sys.stdin)["devices"].items() if "iOS-" in runtime
             for device in devices if device["name"] == name]
    if not found:
        sys.exit(f"No available simulator named {name!r}. See xcrun simctl list devices available.")
    print(max(found)[1])' {{quote(device)}})
    xcodebuild -project MFlow.xcodeproj -scheme MFlowiOS -configuration Debug -destination "id=$udid" \
        -derivedDataPath DerivedData -quiet build
    # Xcode 27 replaces Simulator with DeviceHub.
    open -b com.apple.iphonesimulator --args -CurrentDeviceUDID "$udid" 2> /dev/null || open -b com.apple.dt.Devices
    xcrun simctl bootstatus "$udid" -b > /dev/null
    xcrun simctl install "$udid" DerivedData/Build/Products/Debug-iphonesimulator/MFlow.app
    xcrun simctl launch --terminate-running-process "$udid" \
        "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' DerivedData/Build/Products/Debug-iphonesimulator/MFlow.app/Info.plist)"

release products_dir="DerivedData/Build/Products/Release": generate
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Release -destination 'generic/platform=macOS' -derivedDataPath DerivedData CONFIGURATION_BUILD_DIR={{quote(absolute_path(products_dir))}} build | xcbeautify

# Set the marketing version (e.g. just set-version 0.2.0) without changing the build number.
set-version $version:
    #!/usr/bin/env python3
    import os, re, sys
    from pathlib import Path

    version = os.environ["version"]
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        sys.exit("Expected a numeric marketing version such as 0.2.0.")
    config = Path("Config/Version.xcconfig")
    settings = config.read_text()
    updated, count = re.subn(r"(?m)^([ \t]*MARKETING_VERSION[ \t]*=[ \t]*)[0-9.]+(?=[ \t]*(?://.*)?$)",
                             lambda match: match[1] + version, settings)
    if count != 1:
        sys.exit(f"Expected exactly one numeric MARKETING_VERSION in {config}.")
    if updated != settings:
        sys.path.insert(0, "Scripts")
        import changelog
        changelog.clear_published()
        config.write_text(updated)
    print(f"Marketing version: {version}")

# Test and notarize HEAD, then tag the built version and publish it on GitHub.
publish-release:
    uv run --no-project --with markdown-it-py==4.0.0 python Scripts/publish-release.py

# Preview the GitHub release body for the committed HEAD.
release-notes:
    @python3 Scripts/publish-release.py --preview

test-release:
    uv run --no-project --with markdown-it-py==4.0.0 python -m unittest discover -s Scripts -p 'test_*.py'

# Build the signed Release app, quit MFlow if running, and install it.
install: release
    if [[ -n "$(lsappinfo find bundleid=com.paulgessinger.MFlow)" ]]; then osascript -e 'tell application id "com.paulgessinger.MFlow" to quit'; fi
    mkdir -p {{quote(install_dir / "MFlow.app")}}
    /usr/bin/rsync --archive --extended-attributes --checksum --delete-after DerivedData/Build/Products/Release/MFlow.app/ {{quote(install_dir / "MFlow.app")}}/
    @echo Installed {{quote(install_dir / "MFlow.app")}}

# Link the helper from an installed copy of MFlow into your local bin directory.
install-cli:
    #!/usr/bin/env bash
    set -euo pipefail
    helper={{quote(install_dir / "MFlow.app/Contents/Helpers/mflow")}}
    destination={{quote(cli_dir / "mflow")}}
    [[ -x "$helper" ]] || { echo "Run just install first." >&2; exit 1; }
    mkdir -p {{quote(cli_dir)}}
    if [[ -L "$destination" && "$(readlink "$destination")" == "$helper" ]]; then exit 0; fi
    ln -s "$helper" "$destination"

test: test-release test-mac test-ios

# Run the core API tests and the app-hosted Mac tests.
test-mac: generate
    swift test
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Debug -destination 'platform=macOS' test | xcbeautify

# Run the app-hosted iOS tests in the Simulator on the newest iOS that has this device.
test-ios device="iPhone 18 Pro": generate
    xcodebuild -project MFlow.xcodeproj -scheme MFlowiOS -configuration Debug \
        -destination {{quote("platform=iOS Simulator,OS=latest,name=" + device)}} test | xcbeautify

# Measure first displayed frames for synthetic switches on an unlocked Mac.
benchmark-transcript: (_benchmark "TranscriptBenchmarkTests")

# Measure scrolling on an unlocked Mac, optionally rerunning one round (1–4).
benchmark-scroll round="": (_benchmark (if round == "" { "TranscriptScrollBenchmarkTests" } else { "TranscriptScrollBenchmarkTests/testRound" + round }))

# Profile main-thread work without requiring screen capture.
benchmark-scroll-layout: (_benchmark "TranscriptScrollBenchmarkTests/testLayoutProfile")

# Scroll the native prototype manually with anonymized layouts. Close its window to finish.
preview-native-scroll: (_benchmark "TranscriptScrollBenchmarkTests/testNativePreview" "MFLOW_CACHED_SCROLL_BENCHMARK MFLOW_NATIVE_SCROLL_PREVIEW")

# Measure just the integrated transcript with anonymized local message layouts.
benchmark-scroll-production pass="app": (_benchmark \
    ("TranscriptScrollBenchmarkTests/testCachedProduction" \
    + (if pass == "app" { "" } else if pass == "display" { "Display" } else { error("Choose app or display") })) \
    "MFLOW_CACHED_SCROLL_BENCHMARK")

# Compare the docked composer with the floating composer on the same native table.
benchmark-scroll-composer pass="app": (_benchmark \
    ("TranscriptScrollBenchmarkTests/testCachedComposer" \
    + (if pass == "app" { "" } else if pass == "display" { "Display" } else { error("Choose app or display") })) \
    "MFLOW_CACHED_SCROLL_BENCHMARK")

# Compare scrolling with text controls always mounted and with deferred controls.
benchmark-scroll-controls pass="app": (_benchmark \
    ("TranscriptScrollBenchmarkTests/testCachedControls" \
    + (if pass == "app" { "" } else if pass == "display" { "Display" } else { error("Choose app or display") })) \
    "MFLOW_CACHED_SCROLL_BENCHMARK")

# Compare the production table with pre-rendered tiles and a document of live cells.
benchmark-scroll-documents pass="app": (_benchmark \
    ("TranscriptScrollBenchmarkTests/testCachedDocuments" \
    + (if pass == "app" { "" } else if pass == "display" { "Display" } else { error("Choose app or display") })) \
    "MFLOW_CACHED_SCROLL_BENCHMARK")

# Opt in to deriving anonymous message shapes from MFlow's local SQLite cache.
benchmark-scroll-cached pass="app" order="forward": (_benchmark \
    ("TranscriptScrollBenchmarkTests/testCached" \
    + (if pass == "app" { "Renderers" } else if pass == "display" { "Display" } else { error("Choose app or display") }) \
    + (if order == "forward" { "" } else if order == "reverse" { "Reverse" } else { error("Choose forward or reverse") })) \
    "MFLOW_CACHED_SCROLL_BENCHMARK")

_benchmark suite extra="": generate
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Release -destination 'platform=macOS' \
        -parallel-testing-enabled NO ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES \
        SWIFT_COMPILATION_MODE=incremental 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) MFLOW_TRANSCRIPT_BENCHMARK {{extra}}' \
        -only-testing:MFlowMacTests/{{quote(suite)}} test | grep -E 'Transcript (benchmark|scroll)|Test skipped|: error:|TEST (SUCCEEDED|FAILED)'
