#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output="$repo/build-beam-opencv"
device="$output/iphoneos"
version=4.12.0
archive_sha=44c106d5bb47efec04e531fd93008b3fcd1d27138985c5baf4eafac0e1ec9e9d
stamp="$version $archive_sha arm64 iOS 15.6"

if [ ! -s "$device/lib/libbeam_opencv.a" ] ||
   [ ! -s "$device/include/opencv4/opencv2/calib3d.hpp" ] ||
   [ ! -f "$device/stamp" ] ||
   [ "$(cat "$device/stamp")" != "$stamp" ]; then
    work=$(mktemp -d "${TMPDIR:-/tmp}/beam-opencv.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    curl --fail --location --silent --show-error --retry 2 \
        "https://codeload.github.com/opencv/opencv/tar.gz/refs/tags/$version" -o "$work/opencv.tar.gz"
    printf '%s  %s\n' "$archive_sha" "$work/opencv.tar.gz" | shasum -a 256 -c
    tar -xf "$work/opencv.tar.gz" -C "$work"
    cmake -S "$work/opencv-$version" -B "$work/build" \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.6 \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$device" \
        -DBUILD_LIST=calib3d,features2d -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF \
        -DWITH_ADE=OFF -DWITH_OPENCL=OFF -DWITH_IPP=OFF -DWITH_ITT=OFF \
        -DWITH_QUIRC=OFF -DWITH_EIGEN=OFF -DWITH_FFMPEG=OFF -DWITH_PROTOBUF=OFF
    cmake --build "$work/build" --parallel 8
    cmake --install "$work/build"
    xcrun libtool -static -o "$device/lib/libbeam_opencv.a" \
        "$device/lib/libopencv_calib3d.a" "$device/lib/libopencv_features2d.a" \
        "$device/lib/libopencv_imgproc.a" "$device/lib/libopencv_flann.a" "$device/lib/libopencv_core.a"
    xcrun lipo -verify_arch arm64 "$device/lib/libbeam_opencv.a"
    printf '%s\n' "$stamp" > "$device/stamp"
fi

cat > "$output/BeamOpenCV.generated.xcconfig" <<'CONFIG'
GCC_PREPROCESSOR_DEFINITIONS[sdk=iphoneos*] = $(inherited) BEAM_ENABLE_OPENCV=1
BEAM_OPENCV_INCLUDE[sdk=iphoneos*] = $(SRCROOT)/../../build-beam-opencv/iphoneos/include/opencv4
BEAM_OPENCV_LINK[sdk=iphoneos*] = $(SRCROOT)/../../build-beam-opencv/iphoneos/lib/libbeam_opencv.a
CONFIG
