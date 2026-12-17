#!/bin/bash
# Builds MFlow for Linux as a Flatpak: .build/MFlow.flatpak
#
#   ./build.sh            release build
#   ./build.sh --debug    debug build
#   ./build.sh --test     run the tests instead
#
# Everything is compiled inside the GNOME SDK, so nothing else needs to be installed:
#   flatpak install --user flathub org.gnome.Sdk//50 org.freedesktop.Sdk.Extension.swift6//25.08
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
id=com.paulgessinger.MFlow.Devel
here=$PWD
repository=$(dirname "$here")

in_sdk() {
    flatpak run --devel --share=network --filesystem="$repository" --cwd="$here" \
        ${MFLOW_NETWORK_TESTS:+--env=MFLOW_NETWORK_TESTS=1} \
        --env=PATH=/usr/lib/sdk/swift6/bin:/usr/bin --command="$1" org.gnome.Sdk//50 "${@:2}"
}

if ! flatpak info org.gnome.Sdk//50 >/dev/null 2>&1 || ! flatpak info org.freedesktop.Sdk.Extension.swift6//25.08 >/dev/null 2>&1; then
    echo "The build tools are missing. Install them with:" >&2
    echo "  flatpak install --user flathub org.gnome.Sdk//50 org.freedesktop.Sdk.Extension.swift6//25.08" >&2
    exit 1
fi

# pkg-config repeats itself about harmless circular dependencies in the SDK.
quietly() { "$@" 2> >(grep -vE 'circular dependency|prohibited flag|mktemp|_ThreadLocal|createTemporaryFile' >&2); }

configuration=release
case "${1:-}" in
    --debug) configuration=debug ;;
    --test) quietly in_sdk swift test; exit ;;
    "") ;;
    *) echo "Unknown option $1" >&2; exit 2 ;;
esac

# Statically linked objects cannot share a build folder with the tests.
quietly in_sdk swift build -c "$configuration" --static-swift-stdlib --scratch-path .build/package --product MFlowLinux

app=$here/.build/flatpak/app
rm -rf "$here/.build/flatpak"
mkdir -p "$here/.build/flatpak"
flatpak build-init "$app" "$id" org.gnome.Sdk org.gnome.Sdk 50
install -Dm755 ".build/package/$configuration/MFlowLinux" "$app/files/bin/mflow"
install -Dm644 ../Mac/StandardEmoji.tsv "$app/files/share/mflow/StandardEmoji.tsv"
install -Dm644 "$id.desktop" "$app/files/share/applications/$id.desktop"
# Flatpak accepts icons up to 512 pixels, and the SDK's only image scaler reads SVG.
cp ../Packaging/AppIcon/MFlow.png .build/flatpak/icon.png
echo '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="1024" height="1024"><image width="1024" height="1024" xlink:href="icon.png"/></svg>' > .build/flatpak/icon.svg
for size in 64 128 256 512; do
    mkdir -p "$app/files/share/icons/hicolor/${size}x$size/apps"
    in_sdk rsvg-convert -w "$size" -h "$size" -o "$app/files/share/icons/hicolor/${size}x$size/apps/$id.png" "$here/.build/flatpak/icon.svg"
done
# The number on the panel icon is drawn over this one.
install -Dm644 "$app/files/share/icons/hicolor/512x512/apps/$id.png" "$app/files/share/mflow/MFlow.png"
flatpak build-finish "$app" --command=mflow --share=network --share=ipc --socket=wayland --socket=fallback-x11 --device=dri \
    --talk-name=org.kde.StatusNotifierWatcher
flatpak build-export --disable-sandbox "$here/.build/flatpak/repo" "$app" >/dev/null
flatpak build-bundle "$here/.build/flatpak/repo" "$here/.build/MFlow.flatpak" "$id"

echo
echo "Built $here/.build/MFlow.flatpak"
echo "Install or update it with:"
echo "  flatpak install --user --reinstall $here/.build/MFlow.flatpak"
