/*
 * Copyright (c) 2026, Beam contributors
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *  * Redistributions of source code must retain the above copyright notice,
 *    this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright notice,
 *    this list of conditions and the following disclaimer in the documentation
 *    and/or other materials provided with the distribution.
 *  * Neither the name of the copyright holder nor the names of its contributors
 *    may be used to endorse or promote products derived from this software without
 *    specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
 * LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */

import Foundation

enum BeamPipeExchange {
    private struct XYZ: Encodable {
        let x: Double
        let y: Double
        let z: Double

        init(_ point: SIMD3<Double>) {
            x = point.x
            y = point.y
            z = point.z
        }
    }

    private struct Placement: Encodable {
        let translationMeters: XYZ
        let yawDegrees: Double
    }

    private struct Pipe: Encodable {
        let id: UUID
        let start: XYZ
        let end: XYZ
        let measuredStart: XYZ
        let measuredEnd: XYZ
        let measuredOutsideDiameterMeters: Float
        let measuredLengthMeters: Float
        let surface: BeamPipeDiameterInfo.Surface?
        let metalOutsideDiameterMeters: Float?
        let nominalDiameterMeters: Float?
        let radialRMSErrorMeters: Float
        let angularCoverageDegrees: Float
    }

    private struct Joint: Encodable {
        let id: String
        let kind: BeamPipeNetwork.Joint.Kind
        let position: XYZ
        let ports: [BeamPipeNetwork.Port]
        let misalignmentMeters: Float
    }

    private struct Equipment: Encodable {
        struct Port: Encodable {
            let position: XYZ
            let outward: XYZ
        }

        let id: UUID
        let center: XYZ
        let along: XYZ
        let up: XYZ
        let across: XYZ
        let dimensionsMeters: XYZ
        let ports: [Port]
    }

    private struct Document: Encodable {
        let schema = "beam.pipe-network"
        let version: Int
        let lengthUnit = "m"
        let sourceCoordinateSystem = BeamPipeGeometryKey.coordinateSystem
        let projectCoordinateSystem = "right_handed_xyz_z_up"
        let sourceGeometry: BeamPipeGeometryKey
        let placement: Placement
        let pipes: [Pipe]
        let acceptedJoints: [Joint]
        let equipment: [Equipment]?
    }

    static func json(_ network: BeamPipeNetwork, geometry: BeamPipeGeometryKey) throws -> Data {
        guard network.hasGeometry, network.isValid, BeamPipeAnnotationStore.validGeometry(geometry) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let pipes = network.segments.sorted { $0.id.uuidString < $1.id.uuidString }.map { segment in
            let fit = segment.measurement
            return Pipe(id: segment.id, start: XYZ(network.placement.project(segment.start)),
                        end: XYZ(network.placement.project(segment.end)),
                        measuredStart: XYZ(network.placement.project(fit.start)),
                        measuredEnd: XYZ(network.placement.project(fit.end)),
                        measuredOutsideDiameterMeters: fit.outsideDiameter, measuredLengthMeters: fit.length,
                        surface: segment.surface, metalOutsideDiameterMeters: segment.metalOutsideDiameterMeters,
                        nominalDiameterMeters: segment.nominalDiameterMeters,
                        radialRMSErrorMeters: fit.radialRMSError, angularCoverageDegrees: fit.angularCoverageDegrees)
        }
        let joints = network.acceptedJoints.sorted { $0.id < $1.id }.map { joint in
            Joint(id: joint.id, kind: joint.kind, position: XYZ(network.placement.project(joint.position)),
                  ports: joint.ports, misalignmentMeters: joint.misalignmentMeters)
        }
        let equipment = network.equipment.sorted { $0.id.uuidString < $1.id.uuidString }.map { element in
            let box = element.measurement
            let placement = network.placement
            return Equipment(id: element.id, center: XYZ(placement.project(box.center)),
                             along: XYZ(placement.projectDirection(box.along)),
                             up: XYZ(placement.projectDirection(box.up)),
                             across: XYZ(placement.projectDirection(box.across)),
                             dimensionsMeters: XYZ(SIMD3<Double>(box.size)),
                             ports: box.ports.map {
                                 Equipment.Port(position: XYZ(placement.project($0.position)),
                                                outward: XYZ(placement.projectDirection($0.outward)))
                             })
        }
        let version = network.usesSurfaceDetails ? 3 : (equipment.isEmpty ? 1 : 2)
        let document = Document(version: version, sourceGeometry: geometry,
                                placement: Placement(translationMeters: XYZ(network.placement.translationMeters),
                                                     yawDegrees: network.placement.yawDegrees),
                                pipes: pipes, acceptedJoints: joints, equipment: equipment.isEmpty ? nil : equipment)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }
}
