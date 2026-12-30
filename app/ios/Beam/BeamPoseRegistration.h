// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#ifndef BeamPoseRegistration_h
#define BeamPoseRegistration_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BeamPoseFeatures BeamPoseFeatures;
int BeamPoseRegistrationAvailable(void);

BeamPoseFeatures *BeamMakePoseFeatures(const uint8_t *luma, int width, int height,
                                       const uint16_t *depthMM, int depthWidth, int depthHeight,
                                       float fx, float fy, float cx, float cy);
void BeamReleasePoseFeatures(BeamPoseFeatures *features);

// Output is a column-major rigid transform from source camera to target camera
// in optical coordinates (right, down, forward). Returns a metric inlier count.
int BeamMatchPoseFeatures(const BeamPoseFeatures *source, const BeamPoseFeatures *target,
                          float *targetFromSource, float *medianError);

#if defined(BEAM_POSE_EXPERIMENTS)
// Host comparison only. These functions neither solve a graph nor alter poses.
typedef struct {
    int pairs;
    float medianMeters;
    float p90Meters;
    float normalRatio;
    float informationRatio;
} BeamPosePlaneEvidence;
float BeamPoseAppearanceScore(const BeamPoseFeatures *a, const BeamPoseFeatures *b);
uint64_t BeamPoseFeatureBytes(const BeamPoseFeatures *features);
int BeamInspectPosePlanes(const BeamPoseFeatures *source, const BeamPoseFeatures *target,
                          const float *targetFromSource, BeamPosePlaneEvidence *evidence);
#endif

#ifdef __cplusplus
}
#endif
#endif
