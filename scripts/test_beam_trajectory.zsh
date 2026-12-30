#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Host-only checks. Never link the iPhone binaries into a macOS test suite.
set -eu
cd "${0:A:h:h}"
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
D=$(mktemp -d "${TMPDIR:-/tmp}/beam-trajectory.XXXXXXXX")
trap 'rm -rf -- "$D"' EXIT
S=$PWD/app/ios/Beam
sources=("$S"/{BeamCaptureFrame,BeamMetalPointCloudRenderer,BeamHEIFColorCodec,BeamScanStore,BeamScanTrajectory,BeamStorageMaintenance,BeamPoseRefinement}.swift)
args=()
libs=()
swift_args=()
if [[ -n "${BEAM_HOST_OPENCV:-}" ]]; then
    cv=${BEAM_HOST_OPENCV:a}
    [[ -f "$cv/include/opencv4/opencv2/core/version.hpp" ]] || { print -u2 "Expected a macOS OpenCV prefix"; exit 66; }
    args=(-DBEAM_ENABLE_OPENCV -DBEAM_POSE_EXPERIMENTS -I"$cv/include/opencv4")
    swift_args=(-D BEAM_POSE_EXPERIMENTS -Xcc -DBEAM_POSE_EXPERIMENTS)
    libs=("$cv/lib"/libopencv_{calib3d,features2d,imgproc,flann,core}.a -lz)
    if [[ -f "$cv/lib/opencv4/3rdparty/libtegra_hal.a" ]]; then
        libs+=("$cv/lib/opencv4/3rdparty/libtegra_hal.a")
    fi
    print "Host OpenCV, pass-aware registration and trajectory integrity"
else
    print "Without OpenCV, only original poses and trajectory integrity"
fi
xcrun clang++ -std=c++17 "${args[@]}" -c "$S/BeamPoseRegistration.cpp" -o "$D/registration.o"
xcrun swiftc -O "${swift_args[@]}" -module-cache-path "$D/modules" -import-objc-header "$S/BeamPoseRegistration.h" \
    "$D/registration.o" "${sources[@]}" app/ios/tests/BeamPoseRefinementTests.swift \
    "${libs[@]}" -lc++ -o "$D/test"
"$D/test"
