#!/usr/bin/env bash
# macOS CI, from Client/IPhoneDirect with Xcode selected
# rustup target add aarch64-apple-ios x86_64-apple-ios
# bash prepare.sh
# cargo fetch --locked --target aarch64-apple-ios --target x86_64-apple-ios
# bash build_ios.sh
set -euo pipefail

cd "$(dirname "$0")"
if [[ ! -f vendor/idevice/idevice/Cargo.toml ]] || ! (
    cd vendor/idevice
    export GIT_CEILING_DIRECTORIES="$(cd .. && pwd -P)"
    git apply --reverse --check ../../patches/idevice.patch
); then
    echo "Missing or unpatched vendor/idevice. Run bash prepare.sh before the offline build." >&2
    exit 1
fi
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
mkdir -p "$CARGO_TARGET_DIR" ../ThirdPartyBuild/xcframeworks
build="$(cd "$CARGO_TARGET_DIR" && pwd -P)"
output="$(cd ../ThirdPartyBuild/xcframeworks && pwd -P)/IPhoneDirect.xcframework"
stage="$(mktemp -d "$build/iphone-direct.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

mkdir "$stage/Headers"
cp include/IPhoneDirect.h "$stage/Headers/"
cat > "$stage/Headers/module.modulemap" <<'MODULE'
module IPhoneDirect {
    header "IPhoneDirect.h"
    export *
}
MODULE

args=()
for target in aarch64-apple-ios x86_64-apple-ios; do
    cargo build --release --locked --offline --target "$target"
    archive="$build/$target/release/libiphone_direct.a"
    test -s "$archive"
    args+=(-library "$archive" -headers "$stage/Headers")
done

bundle="$stage/IPhoneDirect.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$bundle"
for slice in ios-arm64 ios-x86_64-simulator; do
    lib="$bundle/$slice/libiphone_direct.a"
    test -s "$lib"
    arch="${slice#ios-}"
    xcrun lipo "$lib" -verify_arch "${arch%-simulator}"
    for file in IPhoneDirect.h module.modulemap; do
        cmp "$stage/Headers/$file" "$bundle/$slice/Headers/$file"
    done
done

rm -rf "$output"
mv "$bundle" "$output"
