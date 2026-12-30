#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Omit scan arguments for synthetic controls where available. The fixed historical
# sample also requires BEAM_QUALITY_BENCHMARKS to point to the archived 1.20.5 audit.
set -eu
cd "${0:A:h:h}"
root=$PWD
temp_base=${TMPDIR:-/tmp}
run=$(mktemp -d "${temp_base%/}/beam-quality.XXXXXXXX")
log=$run/run.log
print -r -- "log=$log"
result=0
(
    revision=$(git rev-parse HEAD 2>/dev/null) || revision=unversioned
    print -r -- "revision=$revision"
    (( $# >= 1 )) || { print -u2 "Usage: zsh scripts/test_beam_quality.zsh <suite>"; exit 64; }
    suite=$1
    [[ "$suite" =~ '^Beam[a-zA-Z0-9]+Tests$' ]] || { print -u2 "Unknown suite"; exit 64; }
    print -r -- "command=zsh scripts/test_beam_quality.zsh $suite"
    private_inputs=0
    if [[ "$suite" == BeamSlopeMapTests || "$suite" == BeamSlopeValidationTests ||
          ( ( "$suite" == BeamGeometryReplayTests || "$suite" == BeamArchivedPointCloudTests ) && $# == 2 ) ]]; then
        [[ $# == 2 && -d "$2" ]] || { print -u2 "Pass the path to the 15 copied archives"; exit 64; }
        private_inputs=1
        export LC_ALL=C
        baseline="$root/scripts/beam_quality_baseline.py"
        python3 -B "$baseline" tables "$run" || exit $?
        scans=("${2:a}"/*.beamscan(N))
        python3 -B "$baseline" copies "$run" "${scans[@]}" > "$run/sample.json" || exit $?
    elif [[ "$suite" == BeamSlopeReplayTests || "$suite" == BeamSlopeLoadTests ||
            "$suite" == BeamViewFramingTests || "$suite" == BeamTripodReplayTests ]]; then
        start=2
        if [[ "$suite" == BeamSlopeLoadTests ]]; then
            [[ $# -ge 3 && ( "$2" == baseline || "$2" == slope || "$2" == confirmed ) ]] || { print -u2 "Pass baseline|slope|confirmed and copies"; exit 64; }
            start=3
        elif [[ "$suite" == BeamTripodReplayTests && $# != 2 ]]; then
            print -u2 "Pass a copy of the two-pass tripod archive"; exit 64
        fi
        if (( $# >= start )); then
            private_inputs=1
        fi
        for scan in "${@:$start}"; do
            [[ "$scan" == *.beamscan && -d "$scan" && -f "$scan/index.json" ]] || { print -u2 "Expected copied .beamscan packages"; exit 64; }
        done
    elif (( $# != 1 )); then
        print -u2 "Unexpected suite arguments"; exit 64
    elif [[ "$suite" == BeamCoverageSummaryTests ]]; then
        if [[ -n ${BEAM_COVERAGE_COPIES:-} ]]; then
            [[ -d "$BEAM_COVERAGE_COPIES" ]] || { print -u2 "Check BEAM_COVERAGE_COPIES"; exit 64; }
            export BEAM_COVERAGE_COPIES=${BEAM_COVERAGE_COPIES:a}
            private_inputs=1
        else
            unset BEAM_COVERAGE_COPIES
        fi
    fi
    S=$root/app/ios/Beam
    T=$root/app/ios/tests
    base=("$S"/{BeamCaptureFrame,BeamMetalPointCloudRenderer,BeamHEIFColorCodec,BeamScanStore,BeamScanTrajectory}.swift)
    maps=("$S"/{BeamPointMap,BeamScanOverview,BeamGeometrySource,BeamStorageMaintenance,BeamSpatialPointMap,BeamSurfaceVisibility,BeamNativePointCloudExporter}.swift)
    viewer=("$S"/{BeamPipeAnnotationStore,BeamPipeFitter,BeamPipeNetwork,BeamPipeEquipment,BeamMetalSavedSceneRenderer,BeamLivePipeDetector,BeamLivePipeTopology,BeamLivePipeTracker}.swift)
    compiler_flags=()
    args=()
    export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
    case "$suite" in
        BeamTripodReplayTests)
            sources=("${base[@]}")
            args=("${2:a}")
            ;;
        BeamScanTelemetryTests)
            sources=("$S/BeamScanTelemetry.swift")
            compiler_flags=(-D BEAM_DIAGNOSTICS -O)
            args=("$run/diagnostics")
            ;;
        BeamPipeFitterTests) sources=("$S/BeamPipeFitter.swift"); compiler_flags=(-O) ;;
        BeamDetailPhotoExportTests) sources=("${base[@]}" "$S/BeamDetailPhotoExport.swift") ;;
        BeamCoverageSummaryTests) sources=("${base[@]}" "$S/BeamCoverageSummary.swift") ;;
        BeamCoverageStatusTests) sources=("$S/BeamCoverageStatus.swift") ;;
        BeamCapturePolicyTests) sources=("${base[@]}" "$S/BeamCapturePolicy.swift") ;;
        BeamCaptureCoordinatorTests) sources=("$S/BeamCaptureCoordinator.swift") ;;
        BeamStorageMaintenanceTests) sources=("$S/BeamStorageMaintenance.swift") ;;
        BeamScanAlignmentTests) sources=("$S/BeamScanAlignment.swift") ;;
        BeamNativePipeFixtureTests)
            sources=("${base[@]}" "$S"/{BeamPipeFitter,BeamNativePipeSample}.swift)
            compiler_flags=(-O)
            args=("$run/fixtures")
            python3 "$T/make_pipe_scan.py" "$run/fixtures" || exit $?
            ;;
        BeamSlopeMapTests|BeamSlopeLoadTests|BeamSlopeCylinderTests|BeamSlopeValidationTests|BeamSlopeReplayTests|BeamCoverageGuidanceTests|BeamViewFramingTests|BeamPipeAnnotationStoreTests|BeamObservationIndexTests|BeamSurfacePickerTests|BeamArchivedPointCloudTests|BeamScanStoreTests|BeamScanOverviewCacheTests|BeamSpatialPointMapTests|BeamGeometryReplayTests|BeamCoverageReplayTests|BeamSavedPointLayoutTests|BeamMetalPointCloudTests|BeamMeasurementStoreTests|BeamNativeModelUpgradeTests|BeamMeshDensityTests|BeamTextureLocalExposureTests)
            sources=("${base[@]}" "${maps[@]}" "${viewer[@]}" "$S/BeamScanAlignment.swift")
            case "$suite" in
                BeamSlopeMapTests|BeamSlopeLoadTests|BeamSlopeCylinderTests|BeamSlopeValidationTests|BeamSlopeReplayTests)
                    sources+=("$T/BeamSlopeExperiment.swift" "$S"/{BeamCoverageGuidance,BeamCoverageStatus}.swift)
                    compiler_flags=(-O -whole-module-optimization)
                    if [[ "$suite" == BeamSlopeMapTests || "$suite" == BeamSlopeValidationTests ]]; then
                        args=("${scans[@]}")
                    elif [[ "$suite" == BeamSlopeLoadTests || "$suite" == BeamSlopeReplayTests ]]; then
                        if [[ "$suite" == BeamSlopeLoadTests ]]; then
                            compiler_flags=(-O)
                            args=("$2")
                        fi
                        for scan in "${@:$start}"; do args+=("${scan:a}"); done
                    fi
                    ;;
                BeamCoverageGuidanceTests)
                    sources+=("$S"/{BeamCoverageGuidance,BeamCoverageStatus}.swift)
                    for scan in "${@:2}"; do args+=("${scan:a}"); done
                    ;;
                BeamViewFramingTests)
                    sources+=("$S/BeamViewFraming.swift")
                    for scan in "${@:2}"; do args+=("${scan:a}"); done
                    ;;
                BeamPipeAnnotationStoreTests)
                    sources+=("$S/BeamPipeExchange.swift")
                    args=("$run/equipment.json" "$run/diameters.json")
                    ;;
                BeamCoverageReplayTests|BeamSavedPointLayoutTests|BeamMetalPointCloudTests) args=("$S/BeamMetalPointCloud.metal") ;;
                BeamObservationIndexTests|BeamSurfacePickerTests)
                    sources+=("$S"/{BeamObservationIndex,BeamSurfacePicker}.swift)
                    python3 -B "$T/make_quality_scene.py" "$run" || exit $?
                    args=("$run")
                    ;;
                BeamArchivedPointCloudTests)
                    if (( $# == 2 )); then
                        compiler_flags=(-O -whole-module-optimization)
                        args=("${2:a}")
                    fi
                    ;;
                BeamGeometryReplayTests)
                    compiler_flags=(-O -whole-module-optimization)
                    if (( $# == 2 )); then args=("${2:a}"); fi
                    args+=("$S/BeamMetalPointCloud.metal")
                    python3 -B "$T/make_quality_scene.py" "$run" || exit $?
                    ;;
                BeamMeasurementStoreTests) sources+=("$S"/{BeamSurfaceArea,BeamMeasurementStore}.swift) ;;
                BeamNativeModelUpgradeTests|BeamMeshDensityTests|BeamTextureLocalExposureTests)
                    zip_root="${BEAM_DERIVED_DATA:-}/SourcePackages/checkouts/Zip/Zip/minizip"
                    [[ -f "$zip_root/module/module.modulemap" ]] || {
                        print -u2 "Set BEAM_DERIVED_DATA to the Xcode build directory containing the project's Zip checkout"
                        exit 66
                    }
                    zip_root=${zip_root:a}
                    sources+=("$S"/{BeamPoseRefinement,BeamZIP,BeamNativeOBJExporter,BeamSavedContours,BeamTextureExposure,BeamTextureGainField,BeamTextureEdgeSupport,BeamLocalTextureBalance,BeamNativeModel,BeamScanTelemetry,BeamMultiviewPlanes,BeamMeasuredPlaneRegions,BeamGlobalPlanarSurface}.swift)
                    print -r -- "Model compatibility, synthetic plane, without OpenCV"
                    for file in ioapi zip unzip; do
                        xcrun clang -I"$zip_root/include" -c "$zip_root/$file.c" -o "$run/$file.o" || exit $?
                    done
                    xcrun clang++ -std=c++17 -c "$S/BeamPoseRegistration.cpp" -o "$run/registration.o" || exit $?
                    compiler_flags=(-import-objc-header "$S/BeamPoseRegistration.h" "$run"/{registration,ioapi,zip,unzip}.o
                                    -lc++ -Xcc "-fmodule-map-file=$zip_root/module/module.modulemap" -lz)
                    if [[ "$suite" == BeamNativeModelUpgradeTests ]]; then
                      fixture=$(python3 -B "$T/make_ruler_scan.py" "$run") || exit $?
                      args=("$fixture")
                    fi
                    ;;
            esac
            ;;
        *) print -u2 "Unknown suite"; exit 64 ;;
    esac
    cd "$run" || exit $?
    xcrun swiftc -module-cache-path "$run/modules" "${compiler_flags[@]}" "${sources[@]}" "$T/$suite.swift" -o "$run/test" || exit $?
    if (( private_inputs )); then
        # Swift may embed file URLs in uncaught errors. Preserve ordinal progress only.
        "$run/test" "${args[@]}" 2>/dev/null || {
            code=$?
            print -u2 "Replay failed. Check the copied scans and suite requirements."
            exit "$code"
        }
    else
        "$run/test" "${args[@]}" || exit $?
    fi
    if [[ "$suite" == BeamPipeAnnotationStoreTests ]]; then
        python3 -B "$root/scripts/tests/test_beam_revit_alignment.py" "$root/scripts/beam_pipe_revit_dynamo.py" "${args[@]}" || exit $?
    fi
) >"$log" 2>&1 || result=$?
rm -rf -- "$run/modules"
print -r -- "exit=$result" >>"$log"
cat "$log"
exit "$result"
