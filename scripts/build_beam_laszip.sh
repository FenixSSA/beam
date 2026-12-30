#!/bin/sh
# Copyright (c) 2026, Beam contributors
# Distributed under the repository's license.

set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
destination=${1:-"$repo/build-beam-laszip/iphoneos"}
tag=3.5.0
commit=fa089bd8b2b4ca5631e199d257374c32a125f73f
patch="$repo/scripts/laszip-ios.patch"

if ! command -v cmake >/dev/null 2>&1 || ! xcrun --sdk iphoneos --show-sdk-path >/dev/null; then
    echo "Building LASzip for Beam requires CMake and the Xcode iPhoneOS SDK." >&2
    exit 1
fi

patch_digest=$(shasum -a 256 "$patch" | awk '{ print $1 }')
stamp="$commit $patch_digest arm64 iOS 15.6"
if [ -s "$destination/lib/liblaszip.a" ] &&
    [ -s "$destination/include/laszip/laszip_api.h" ] &&
    [ -s "$destination/include/laszip/laszip_common.h" ] &&
    [ -f "$destination/beam-laszip-build" ] &&
    [ "$(cat "$destination/beam-laszip-build")" = "$stamp" ]; then
    printf '%s\n' "$destination"
    exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/beam-laszip.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$tag" \
    https://github.com/LASzip/LASzip.git "$work/source"
if [ "$(git -C "$work/source" rev-parse HEAD)" != "$commit" ]; then
    echo "The LASzip release does not match Beam's pinned commit." >&2
    exit 1
fi
git -C "$work/source" apply "$patch"

cmake -S "$work/source" -B "$work/build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.6 \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.10 \
    -DCMAKE_BUILD_TYPE=Release \
    -DLASZIP_BUILD_STATIC=ON
cmake --build "$work/build" --target laszip --parallel
xcrun lipo -verify_arch arm64 "$work/build/lib/liblaszip.a"

mkdir -p "$destination/lib" "$destination/include/laszip"
cp "$work/build/lib/liblaszip.a" "$destination/lib/liblaszip.a"
cp "$work/source/dll/laszip_api.h" "$work/source/include/laszip/laszip_common.h" "$destination/include/laszip/"
cp "$work/build/include/laszip/laszip_api_version.h" "$destination/include/laszip/"
printf '%s\n' "$stamp" > "$destination/beam-laszip-build"
printf '%s\n' "$destination"
