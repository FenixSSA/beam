#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors
# Usage: zsh scripts/test_beam_laz_exports.zsh [pinned-codeload-archive.tar.gz]
set -eu
(( $# <= 1 )) || { print -u2 'Expected at most one local LASzip source archive'; exit 64; }
root=${0:A:h:h}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
temp_base=${TMPDIR:-/tmp}
run=$(mktemp -d "${temp_base%/}/beam-laz-test.XXXXXXXX")
trap 'rm -rf -- "$run"' EXIT
trap 'exit 1' HUP INT TERM

# Build the same patched source as the device, targeting the Mac for this test only.
commit=$(sed -n 's/^commit=//p' "$root/scripts/build_beam_laszip.sh")
digest=8166649112f128085d0ef58a49ee927f4df398136e68a25efd03f0758ab2b499
if (( $# == 1 )); then
    archive=${1:a}
else
    archive="$run/codec.tar.gz"
    curl -fsSL --max-time 120 "https://codeload.github.com/LASzip/LASzip/tar.gz/$commit" -o "$archive"
fi
[[ $(shasum -a 256 "$archive" | awk '{ print $1 }') == "$digest" ]] || {
    print -u2 "LASzip source checksum mismatch for $commit"
    exit 1
}
tar -xzf "$archive" -C "$run"
codec="$run/LASzip-$commit"
patch -d "$codec" -p1 < "$root/scripts/laszip-ios.patch"
cmake -S "$codec" -B "$run/build" -DCMAKE_POLICY_VERSION_MINIMUM=3.10 -DCMAKE_BUILD_TYPE=Release -DLASZIP_BUILD_STATIC=ON
cmake --build "$run/build" --target laszip --parallel 4

S="$root/app/ios/Beam"
T="$root/app/ios/tests"
headers=(-I"$codec/dll" -I"$codec/include/laszip" -I"$run/build/include/laszip")
library="$run/build/lib/liblaszip.a"
xcrun clang++ -std=c++17 "${headers[@]}" -DBEAM_MAC_LAZ_TEST -c "$S/BeamLAZBridge.cpp" -o "$run/bridge.o"
xcrun clang++ -std=c++17 "${headers[@]}" "$T/BeamLAZExportReader.cpp" "$library" -o "$run/check-laz"
sources=("$S"/{BeamCaptureFrame,BeamMetalPointCloudRenderer,BeamHEIFColorCodec,BeamScanStore,BeamScanTrajectory}.swift
         "$S"/{BeamPointMap,BeamScanOverview,BeamGeometrySource,BeamStorageMaintenance,BeamSpatialPointMap,BeamSurfaceVisibility,BeamNativePointCloudExporter}.swift
         "$S"/{BeamPipeAnnotationStore,BeamPipeFitter,BeamPipeNetwork,BeamPipeEquipment,BeamMetalSavedSceneRenderer,BeamLivePipeDetector,BeamLivePipeTopology,BeamLivePipeTracker}.swift
         "$S/BeamScanAlignment.swift")
xcrun swiftc -module-cache-path "$run/modules" -D BEAM_MAC_LAZ_TEST -import-objc-header "$S/BeamLAZBridge.h" \
    "${sources[@]}" "$T/BeamArchivedPointCloudTests.swift" "$run/bridge.o" "$library" -lc++ -o "$run/test"
"$run/test"
