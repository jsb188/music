#!/bin/zsh
set -eu
cd "${0:A:h:h}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-cache"
swift build -c release --disable-sandbox --cache-path "$PWD/.build/cache"
app="$PWD/build/Music.app"
applications_dir="${MUSIC_APPLICATIONS_DIR:-/Applications}"
installed_app="$applications_dir/Music.app"
build_stage=""
install_stage=""
install_complete=0

cleanup() {
    local result=$?
    if [[ -n "$install_stage" && -e "$install_stage/previous.app" && "$install_complete" != 1 ]]; then
        # Keep the previous app recoverable even if installation is interrupted.
        if [[ ! -e "$installed_app" ]]; then
            if ! mv "$install_stage/previous.app" "$installed_app"; then
                echo "Could not restore the previous app; it remains at $install_stage/previous.app" >&2
                return "$result"
            fi
        else
            echo "Previous app retained at $install_stage/previous.app" >&2
            return "$result"
        fi
    fi
    [[ -z "$build_stage" ]] || rm -rf "$build_stage"
    [[ -z "$install_stage" ]] || rm -rf "$install_stage"
    return "$result"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$PWD/build" "$applications_dir"
build_stage="$(mktemp -d "$PWD/build/.Music-build.XXXXXX")"
staged_app="$build_stage/Music.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
cp .build/release/Music "$staged_app/Contents/MacOS/Music"
cp Resources/Info.plist "$staged_app/Contents/Info.plist"
cp Resources/AppIcon.icns "$staged_app/Contents/Resources/AppIcon.icns"
codesign --force --sign - --entitlements Resources/Music.entitlements "$staged_app"
codesign --verify --strict "$staged_app"
rm -rf "$app"
mv "$staged_app" "$app"
echo "Built $app"

# Finish copying and verifying before moving the existing installation aside.
# Staging on the destination filesystem makes the final moves rename operations.
install_stage="$(mktemp -d "$applications_dir/.Music-install.XXXXXX")"
ditto "$app" "$install_stage/Music.app"
codesign --verify --strict "$install_stage/Music.app"
if [[ -e "$installed_app" ]]; then
    mv "$installed_app" "$install_stage/previous.app"
fi
mv "$install_stage/Music.app" "$installed_app"
install_complete=1
echo "Installed $installed_app"

# Registration is best-effort: a Spotlight failure does not undo a valid install.
if [[ "${MUSIC_REFRESH_DESKTOP:-1}" == 1 ]]; then
    touch "$installed_app"
    if ! /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$installed_app"; then
        echo "Installed successfully; macOS could not refresh app registration." >&2
    fi
    if killall -u "$(id -un)" Dock 2>/dev/null; then
        echo "Restarted Dock to refresh the app icon"
    fi
fi
