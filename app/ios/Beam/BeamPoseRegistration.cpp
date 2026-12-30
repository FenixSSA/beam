// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#include "BeamPoseRegistration.h"

#if defined(BEAM_ENABLE_OPENCV)
#include <opencv2/calib3d.hpp>
#include <opencv2/features2d.hpp>
#include <opencv2/imgproc.hpp>


#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <vector>

int BeamPoseRegistrationAvailable(void) { return 1; }

struct BeamPoseFeatures {
    cv::Mat descriptors;
    cv::Matx33d intrinsics;
    std::vector<cv::KeyPoint> keys;
    std::vector<cv::Point3f> points;
    int width, height;
#if defined(BEAM_POSE_EXPERIMENTS)
    std::array<float, 1024> signature{};
    std::vector<uint16_t> depth;
    int depthWidth, depthHeight;
#endif
};

#if defined(BEAM_POSE_EXPERIMENTS)
// A small visual vocabulary without an external training set. Each SIFT
// descriptor votes for the dominant orientation of its four spatial quadrants.
static void beamMakeSignature(BeamPoseFeatures &frame)
{
    for (int i = 0; i < frame.descriptors.rows; ++i) {
        const auto *row = frame.descriptors.ptr<uint8_t>(i);
        unsigned word = 0;
        for (int q = 0; q < 4; ++q) {
            int histogram[8] = {};
            const int first = (q / 2) * 8 + (q % 2) * 2;
            for (int offset : {0, 1, 4, 5}) {
                for (int j = 0; j < 8; ++j) histogram[j] += row[(first + offset) * 8 + j];
            }
            word = word * 8 + static_cast<unsigned>(std::max_element(histogram, histogram + 8) - histogram);
        }
        frame.signature[(word * 2654435761u) >> 22] += 1;
    }
    for (float &v : frame.signature) v = std::sqrt(v / frame.descriptors.rows);
}

float BeamPoseAppearanceScore(const BeamPoseFeatures *a, const BeamPoseFeatures *b)
{
    if (!a || !b) return 0;
    float sum = 0;
    for (size_t i = 0; i < a->signature.size(); ++i) sum += a->signature[i] * b->signature[i];
    return std::min(1.0f, sum);
}

uint64_t BeamPoseFeatureBytes(const BeamPoseFeatures *features)
{
    if (!features) return 0;
    return sizeof(*features) + features->descriptors.total() * features->descriptors.elemSize()
        + features->keys.capacity() * sizeof(cv::KeyPoint) + features->points.capacity() * sizeof(cv::Point3f)
        + features->depth.capacity() * sizeof(uint16_t);
}

// Reproject into an independent depth grid after SIFT and PnP. Each target
// pixel contributes at most once, including at repeated SIFT scales.
int BeamInspectPosePlanes(const BeamPoseFeatures *source, const BeamPoseFeatures *target,
                          const float *targetFromSource, BeamPosePlaneEvidence *evidence)
{
    if (!source || !target || !targetFromSource || !evidence) return 0;
    *evidence = {};
    try {
        const int w = target->depthWidth, h = target->depthHeight;
        const double sx = double(w) / target->width, sy = double(h) / target->height;
        const double fx = target->intrinsics(0,0) * sx, fy = target->intrinsics(1,1) * sy;
        const double cx = (target->intrinsics(0,2) + 0.5) * sx, cy = (target->intrinsics(1,2) + 0.5) * sy;
        const auto at = [&](int x, int y) {
            double z = target->depth[y*w + x] * 0.001;
            return cv::Vec3d((x + 0.5 - cx) * z / fx, (y + 0.5 - cy) * z / fy, z);
        };
        cv::Matx34d pose;
        for (int c = 0; c < 4; ++c)
            for (int r = 0; r < 3; ++r) pose(r,c) = targetFromSource[4*c + r];
        std::vector<uint8_t> seen(w*h, 0);
        struct Pair { cv::Vec3d point, normal; double error; };
        std::vector<Pair> pairs;
        std::vector<double> errors;
        for (const auto &point : source->points) {
            if (point.z <= 0) continue;
            const cv::Vec3d p = pose * cv::Vec4d(point.x, point.y, point.z, 1);
            if (!(p[2] > 0)) continue;
            const double u = p[0] * fx / p[2] + cx, v = p[1] * fy / p[2] + cy;
            if (!(u >= 1 && u < w-1 && v >= 1 && v < h-1)) continue;
            const int x = int(u), y = int(v);
            if (seen[y*w+x] || target->depth[y*w+x] == 0) continue;
            seen[y*w+x] = 1;
            const auto left = at(x-1,y), right = at(x+1,y), top = at(x,y-1), bottom = at(x,y+1);
            if (std::min({left[2], right[2], top[2], bottom[2]}) <= 0) continue;
            const cv::Vec3d cross = (right-left).cross(bottom-top);
            const double length = cv::norm(cross);
            if (!(length > 1e-9)) continue;
            const cv::Vec3d n = cross / length;
            const double residual = std::abs(n.dot(p - at(x, y)));
            pairs.push_back({p, n, residual});
            errors.push_back(residual);
        }
        if (pairs.size() < 24) return 0;
        std::sort(errors.begin(), errors.end());
        evidence->pairs = static_cast<int>(pairs.size());
        evidence->medianMeters = float(errors[errors.size()/2]);
        evidence->p90Meters = float(errors[errors.size()*9/10]);
        // Center the Jacobian and normalize rotational columns by the RMS
        // radius so the condition test is invariant to translation and scale.
        const double gate = std::max(0.008, 3.0 * evidence->medianMeters);
        cv::Vec3d center(0,0,0);
        int count = 0;
        for (const auto &sample : pairs) if (sample.error <= gate) { center += sample.point; ++count; }
        if (count < 24) return 0;
        center /= count;
        double squared = 0;
        for (const auto &sample : pairs) if (sample.error <= gate) {
            const auto p = sample.point - center;
            squared += p.dot(p);
        }
        const double scale = std::sqrt(squared / count);
        if (!(scale > 0.025)) return 0;
        auto normals = cv::Matx33d::zeros();
        auto information = cv::Matx<double,6,6>::zeros();
        for (const auto &sample : pairs) if (sample.error <= gate) {
            const auto &n = sample.normal;
            const auto w = ((sample.point - center) / scale).cross(n);
            const cv::Vec<double,6> j(n[0], n[1], n[2], w[0], w[1], w[2]);
            normals += n * n.t();
            information += j * j.t();
        }
        cv::Mat normalValues, poseValues;
        if (!cv::eigen(normals, normalValues) || !cv::eigen(information, poseValues)) return 0;
        evidence->normalRatio = float(std::max(0.0, normalValues.at<double>(2) / normalValues.at<double>(0)));
        evidence->informationRatio = float(std::max(0.0, poseValues.at<double>(5) / poseValues.at<double>(0)));
        return 1;
    } catch (const std::exception &) {
        return 0;
    }
}
#endif

BeamPoseFeatures *BeamMakePoseFeatures(const uint8_t *luma, int width, int height,
                                       const uint16_t *depthMM, int depthWidth, int depthHeight,
                                       float fx, float fy, float cx, float cy)
{
    if (!luma || !depthMM || width < 16 || height < 16 || depthWidth < 2 || depthHeight < 2 ||
            fx <= 0 || fy <= 0) return nullptr;
    try {
        auto set = std::make_unique<BeamPoseFeatures>();
        set->width = width;
        set->height = height;
        set->intrinsics = cv::Matx33d(fx, 0, cx, 0, fy, cy, 0, 0, 1);
        const cv::Mat photo(height, width, CV_8UC1, const_cast<uint8_t *>(luma));
        cv::SIFT::create(1100, 3, 0.02, 8, 1.6, CV_8U, true)->detectAndCompute(
            photo, cv::noArray(), set->keys, set->descriptors);
        if (set->keys.size() < 24) return nullptr;
#if defined(BEAM_POSE_EXPERIMENTS)
        set->depthWidth = depthWidth;
        set->depthHeight = depthHeight;
        set->depth.assign(depthMM, depthMM + size_t(depthWidth) * depthHeight);
        beamMakeSignature(*set);
#endif
        set->points.reserve(set->keys.size());
        for (const auto &key : set->keys) {
            const int x = static_cast<int>((key.pt.x + 0.5f) * depthWidth / width);
            const int y = static_cast<int>((key.pt.y + 0.5f) * depthHeight / height);
            const float z = x >= 0 && x < depthWidth && y >= 0 && y < depthHeight
                ? depthMM[y * depthWidth + x] * 0.001f : 0;
            set->points.emplace_back((key.pt.x - cx) * z / fx, (key.pt.y - cy) * z / fy, z);
        }
        return set.release();
    } catch (const std::exception &) {
        return nullptr;
    }
}

void BeamReleasePoseFeatures(BeamPoseFeatures *features)
{
    delete features;
}

int BeamMatchPoseFeatures(const BeamPoseFeatures *source, const BeamPoseFeatures *target,
                          float *targetFromSource, float *medianError)
{
    if (!source || !target || !targetFromSource || !medianError) return 0;
    try {
        std::vector<std::vector<cv::DMatch>> candidates;
        cv::BFMatcher(cv::NORM_L2).knnMatch(source->descriptors, target->descriptors, candidates, 2);
        std::vector<cv::Point3f> src, dst;
        std::vector<cv::Point2f> targetPixels;
        for (const auto &pair : candidates) {
            if (pair.size() < 2 || pair[0].distance >= 0.75f * pair[1].distance) continue;
            const auto &match = pair[0];
            const cv::Point3f point = source->points[match.queryIdx];
            if (point.z <= 0) continue;
            src.push_back(point);
            dst.push_back(target->points[match.trainIdx]);
            targetPixels.push_back(target->keys[match.trainIdx].pt);
        }
        if (src.size() < 24) return 0;

        cv::Mat rvec, tvec;
        std::vector<int> inliers;
        const float tolerance = std::max(1.6f, target->width * 3.0f / 720.0f);
        if (!cv::solvePnPRansac(src, targetPixels, target->intrinsics, cv::noArray(), rvec, tvec,
                false, 1000, tolerance, 0.997, inliers, cv::SOLVEPNP_EPNP) || inliers.size() < 24) return 0;

        std::vector<cv::Point3f> kept;
        std::vector<cv::Point2f> image;
        for (const int index : inliers) {
            kept.push_back(src[index]);
            image.push_back(targetPixels[index]);
        }
        const cv::Rect bounds = cv::boundingRect(image);
        if (bounds.width < target->width * 0.10f || bounds.height < target->height * 0.10f) return 0;
        cv::solvePnPRefineLM(kept, image, target->intrinsics, cv::noArray(), rvec, tvec);
        cv::Matx33d rotation;
        cv::Rodrigues(rvec, rotation);
        const cv::Vec3d translation(tvec.at<double>(0), tvec.at<double>(1), tvec.at<double>(2));
        std::vector<double> errors;
        for (const int index : inliers) {
            if (dst[index].z <= 0) continue;
            const auto &a = src[index], &b = dst[index];
            const auto point = rotation * cv::Vec3d(a.x, a.y, a.z) + translation;
            errors.push_back(cv::norm(point - cv::Vec3d(b.x, b.y, b.z)));
        }
        if (errors.size() < 17) return 0;
        const auto middle = errors.begin() + errors.size() / 2;
        std::nth_element(errors.begin(), middle, errors.end());
        if (!std::isfinite(*middle) || *middle >= 0.035) return 0;

        for (int c = 0; c < 3; ++c) {
            for (int r = 0; r < 3; ++r) targetFromSource[4*c+r] = static_cast<float>(rotation(r,c));
            targetFromSource[4*c+3] = 0.0f;
        }
        for (int i = 0; i < 3; ++i) targetFromSource[12+i] = static_cast<float>(translation[i]);
        targetFromSource[15] = 1.0f;
        *medianError = static_cast<float>(*middle);
        return static_cast<int>(errors.size());
    } catch (const std::exception &) {
        return 0;
    }
}


#else
int BeamPoseRegistrationAvailable(void) { return 0; }
BeamPoseFeatures *BeamMakePoseFeatures(const uint8_t *, int, int, const uint16_t *, int, int,
                                       float, float, float, float) { return nullptr; }
void BeamReleasePoseFeatures(BeamPoseFeatures *) {}
int BeamMatchPoseFeatures(const BeamPoseFeatures *, const BeamPoseFeatures *, float *, float *) { return 0; }
#endif
