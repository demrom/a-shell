#!/bin/bash
# Build the pinned process-runtime Mini in the existing App build workflow.
set -euo pipefail

ci=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
inputs=${1:?expected Actions source checkout directory}
output=${2:?expected Actions output directory}
source_app="$inputs/app"
runtime="$inputs/ios_system"
command="$inputs/WasmKitCommand"

# The wrapper gitlink is the engine pin; don't build the HEAD of a moving branch.
engine=$(git -C "$command" rev-parse HEAD:WasmKit)
test "$(git -C "$command/WasmKit" rev-parse HEAD)" = "$engine"
{
    printf 'Process API inputs (Git commits):\n\n'
    for p in "$ci" "$source_app" "$runtime" "$command" "$command/WasmKit" "$source_app/SwiftTerm"; do
        printf -- '- %s: %s\n' "${p##*/}" "$(git -C "$p" rev-parse HEAD)"
    done
    printf -- '- GNU packages (not embedded): 75c3b9797195143593fc229a2e9b77145f199454, run 46224899017\n\n'
} | tee -a "$GITHUB_STEP_SUMMARY"

xcodebuild -version
# Use the exact worker graph of the signed local baseline, not a host with no workers.
# Use the existing lockfile repair from 2fa6b708c: remove the stale Kitura
# graph without changing any of the six live pins. Xcode 26.6 crashed with
# the stale file even in resolvePackageDependencies (run 46228822222).
git -C "$source_app" apply --check "$ci/process-simulator-workers.patch" "$ci/process-simulator-package-pins.patch"
git -C "$source_app" apply "$ci/process-simulator-workers.patch" "$ci/process-simulator-package-pins.patch"

scratch=$(mktemp -d "$RUNNER_TEMP/process-simulator.XXXXXXXX")
# Resolve the six locked versions before staging/building the frameworks.
# The app build uses these checkouts without updating pins.
packages="$scratch/mini-packages"
xcodebuild -resolvePackageDependencies -project "$source_app/a-Shell.xcodeproj" \
    -scheme a-Shell-mini -clonedSourcePackagesDirPath "$packages" \
    -onlyUsePackageVersionsFromResolvedFile
# Keep the six runtime-coupled command frameworks on the app snapshot's pins.
# The newer preview text framework used a different getopt ABI and failed
# the plain-engine control's grep assertion (CI artifact 15298662750).
manifest="$scratch/frameworks.json"
jq -s '.[1] as $overrides | .[0] | .releases += $overrides' \
    "$ci/../xcfs/frameworks.json" "$ci/process-simulator-frameworks.json" > "$manifest"
uv run "$ci/build-app.py" prepare a-Shell-mini simulator --root "$source_app" --manifest "$manifest"
# Scope arm64 to the Simulator SDK: SwiftPM macros/tools run on the Intel host.
settings="$scratch/simulator.xcconfig"
printf '%s\n' 'ARCHS[sdk=iphonesimulator*] = arm64' \
    'ONLY_ACTIVE_ARCH[sdk=iphonesimulator*] = NO' \
    'CODE_SIGNING_ALLOWED = NO' 'CODE_SIGNING_REQUIRED = NO' > "$settings"

build() {
    local project=$1 scheme=$2 derived=$3
    shift 3
    xcodebuild -project "$project" -scheme "$scheme" -configuration Release \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
        -xcconfig "$settings" -jobs 4 COMPILER_INDEX_STORE_ENABLE=NO "$@" build
}

build "$runtime/ios_system.xcodeproj" ios_system "$scratch/runtime" IPHONEOS_DEPLOYMENT_TARGET=15.0
runtime_products="$scratch/runtime/Build/Products/Release-iphonesimulator"
runtime_framework="$runtime_products/ios_system.framework"
xcodebuild -create-xcframework -framework "$runtime_framework" -output "$command/ios_system.xcframework"
# Staged stock libraries remain pinned, except for this matching ABI and Clang module.
app_xcf="$source_app/xcfs/.build/artifacts/xcfs/ios_system/ios_system.xcframework"
mv "$app_xcf" "$scratch/stock-ios_system.xcframework"
ditto "$command/ios_system.xcframework" "$app_xcf"

build "$command/WasmKitCommand.xcodeproj" WasmKitCommand "$scratch/command" \
    -onlyUsePackageVersionsFromResolvedFile IPHONEOS_DEPLOYMENT_TARGET=26.5

port="$source_app/native-deps/herdr-parallel-port"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.5-simulator -fobjc-arc \
    -F "$runtime_products" -I "$source_app/native-deps/herdr-host-bridge/native-pane" \
    -c "$port/RemotePane.m" -o "$scratch/RemotePane.o"

# Make the worker and host share the actual Simulator entitlement, both in the
# Mach-O simulated entitlement section and in the final ad hoc signature.
entitlements="$scratch/groups.plist"
plutil -create xml1 "$entitlements"
plutil -insert 'com\.apple\.security\.application-groups' -array "$entitlements"
plutil -insert 'com\.apple\.security\.application-groups.0' -string group.AsheKube.a-Shell "$entitlements"
cp "$entitlements" "$source_app/phone-group.entitlements"
# Xcode reads relative target entitlement paths from the project directory.
# The pre-sign step is allowed to run on Simulator without an Apple team.
cp "$entitlements" "$source_app/a-Shell/a-Shell.entitlements"

# The worker project patch scopes Simulator support to the three extensions.
# A global SUPPORTED_PLATFORMS also retargets SwiftTerm's macOS generator.
build "$source_app/a-Shell.xcodeproj" a-Shell-mini "$scratch/mini" \
    -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution -skipPackageUpdates \
    PRODUCT_BUNDLE_PREFIX=local.herdr.hostbridge APP_GROUP_PREFIX=AsheKube \
    "HERDR_IOS_SYSTEM_SOURCE=$runtime_framework/Headers" \
    "FRAMEWORK_SEARCH_PATHS=$runtime_products" "HERDR_NATIVE_LINK_FLAGS=$scratch/RemotePane.o"

app="$scratch/a-Shell-mini.app"
ditto --arch arm64 "$scratch/mini/Build/Products/Release-iphonesimulator/a-Shell-mini.app" "$app"
/usr/libexec/PlistBuddy -c 'Set :WasmServerPort 18334' \
    -c 'Add :CFBundleURLTypes:1:CFBundleURLSchemes:0 string ashellprocess29' "$app/Info.plist"
ditto "$scratch/command/Build/Products/Release-iphonesimulator/WasmKitCommand.framework" \
    "$app/Frameworks/WasmKitCommand.framework"

# The native rows load signed registered images. Build and register them before
# sealing the CI artifact; qualification must not patch/re-sign downloaded bytes.
for row in native-fork-rejection native-spawn-setup; do
    case $row in
        native-fork-rejection) name=process-fork-probe; entry=native_fork_rejection_main ;;
        native-spawn-setup) name=process-spawn-probe; entry=native_spawn_setup_main ;;
    esac
    fw="$app/Frameworks/$name.framework"
    mkdir "$fw"
    xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.5-simulator -dynamiclib \
        -D_DARWIN_C_SOURCE -I "$runtime" -F "$runtime_products" -framework ios_system \
        -install_name "@rpath/$name.framework/$name" \
        "$source_app/tests/process-api/$row.c" -o "$fw/$name"
    plutil -create xml1 "$fw/Info.plist"
    plutil -insert CFBundleExecutable -string "$name" "$fw/Info.plist"
    plutil -insert CFBundleIdentifier -string "local.herdr.$name" "$fw/Info.plist"
    plutil -insert CFBundlePackageType -string FMWK "$fw/Info.plist"
    plutil -insert CFBundleVersion -string 1 "$fw/Info.plist"
    for bundle in "$app" "$app"/Extensions/HerdrWorker{A,B,C}.appex; do
        load="$name.framework/$name"
        if [[ $bundle != "$app" ]]; then load="@rpath/$load"; fi
        /usr/libexec/PlistBuddy -c "Add :$row array" -c "Add :$row:0 string $load" \
            -c "Add :$row:1 string $entry" -c "Add :$row:2 string ''" \
            -c "Add :$row:3 string no" "$bundle/commandDictionary.plist"
    done
done

# Mirror the App build's Simulator signing, also checking the process branch's
# Herdr worker point (the current default branch's point is ShellWorker).
base=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
point="$base.HerdrPane"
/usr/libexec/PlistBuddy -c "Print :$point" "$app/Extensions/a_Shell_mini.appexpt" >/dev/null
for fw in "$app"/Frameworks/*.framework; do codesign --force --sign - "$fw"; done
for worker in "$app"/Extensions/HerdrWorker{A,B,C}.appex; do
    info="$worker/Info.plist"
    key=EXAppExtensionAttributes.EXExtensionPointIdentifier
    if ! actual=$(plutil -extract "$key" raw -o - "$info" 2>/dev/null); then
        if ! plutil -extract EXAppExtensionAttributes xml1 -o /dev/null "$info" 2>/dev/null; then
            plutil -insert EXAppExtensionAttributes -dictionary "$info"
        fi
        plutil -insert "$key" -string "$point" "$info"
        actual=$(plutil -extract "$key" raw -o - "$info")
    fi
    test "$actual" = "$point"
    codesign --force --sign - --entitlements "$entitlements" "$worker"
done
shopt -s nullglob
for extension in "$app"/PlugIns/*.appex; do codesign --force --sign - "$extension"; done
codesign --force --sign - --entitlements "$entitlements" "$app"
codesign --verify --deep --strict "$app"
archive="$output/a-Shell-mini-simulator.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
shasum -a 256 "$archive" | tee -a "$GITHUB_STEP_SUMMARY"
