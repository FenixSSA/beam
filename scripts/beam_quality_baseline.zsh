#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Set BEAM_QUALITY_BENCHMARKS to the directory of the archived 1.20.5 audit.
# A full replay requires its original source revision and read-only scan copies.
set -euo pipefail
if (( $# != 1 )); then
    print -u2 'Usage: beam_quality_baseline.zsh --archive-only | DIRECTORY_OF_AUDIT_COPIES'
    exit 2
fi

scripts=${0:A:h}
root=${scripts:h}
revision=d9a87fc5bb4cf9dd4bfa4d08b9655a75e55afcd4
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
python3 -B "$scripts/beam_quality_baseline.py" unpack "$work/audit"
if [[ $1 == --archive-only ]]; then
    python3 -EB "$work/audit/summary.py" "$work/audit"
    python3 -B "$scripts/beam_quality_baseline.py" summary "$work/audit"
    exit 0
fi

[[ -n "$1" && -d "$1" ]] || { print -u2 "Pass a directory of historical copies"; exit 64; }
export LC_ALL=C
scans=("${1:a}"/*.beamscan(N))
python3 -B "$scripts/beam_quality_baseline.py" copies "$work/audit" "${scans[@]}" > "$work/sample.json"
git -C "$root" cat-file -e "$revision^{commit}" 2>/dev/null || {
    print -u2 "Full replay requires the historical 1.20.5 source revision"
    exit 66
}
mkdir "$work/source"
git -C "$root" archive "$revision" app/ios/Beam | tar -x -C "$work/source"
cd "$work/source"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export SWIFT_MODULECACHE_PATH="$work/module-cache"
base=(app/ios/Beam/{BeamCaptureFrame,BeamMetalPointCloudRenderer,BeamHEIFColorCodec,BeamScanStore}.swift)
xcrun swiftc -O "${base[@]}" "$scripts/BeamQualityBaselineRead.swift" -o "$work/preflight"
"$work/preflight" "${scans[@]}" > "$work/device.txt"

# run.zsh creates its own output directory and prints it before compiling.
result=$(mktemp -d)
print "Baseline results: $result"
cp "$work/sample.json" "$work/device.txt" "$result/"
print -r -- "$revision" > "$result/revision.txt"
xcrun swiftc --version > "$result/compiler.txt" 2>&1
# Uncaught Swift errors from the archived driver can include input paths.
PYTHONOPTIMIZE=0 zsh "$work/audit/run.zsh" "${scans[@]}" 2>/dev/null | tee "$result/replay.log" || {
    print -u2 "Historical replay failed. Check Xcode, Metal and the copied archives."
    exit 1
}
raw=$(sed -n '1s/^Output: //p' "$result/replay.log")
cp "$raw"/{frames,overview,controlled}.csv "$result/"
python3 -B "$scripts/beam_quality_baseline.py" compare "$work/audit" "$result" | tee "$result/comparison.txt"
