// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamAutomaticTorchTests {
    private struct Scene {
        var controller = BeamAutomaticTorch()
        var time: TimeInterval = 0
        var isLit = false

        mutating func sample(_ intensity: Double?, seconds: TimeInterval) -> [Bool] {
            var switches: [Bool] = []
            for _ in 0..<Int((seconds * 5).rounded()) {
                time += 0.2
                if let enabled = controller.update(intensity: intensity, time: time, isLit: isLit) {
                    isLit = enabled
                    switches.append(enabled)
                }
            }
            return switches
        }
    }

    static func main() {
        var scene = Scene()
        precondition(scene.sample(700, seconds: 2).isEmpty)
        precondition(scene.sample(90, seconds: 0.4).isEmpty, "A short shadow must not turn on the torch.")
        precondition(scene.sample(700, seconds: 1).isEmpty)
        precondition(scene.sample(90, seconds: 1) == [true])
        precondition(scene.sample(580, seconds: 6).isEmpty, "The torch's own light must not cause oscillation.")
        precondition(scene.sample(850, seconds: 0.6).isEmpty, "A brief bright spot must not turn off the torch.")
        precondition(scene.sample(580, seconds: 1).isEmpty)
        precondition(scene.sample(1000, seconds: 1.6) == [false])
        precondition(scene.sample(750, seconds: 4).isEmpty, "The torch should stay off in a bright room.")

        var reflection = Scene()
        precondition(reflection.sample(80, seconds: 2) == [true])
        precondition(reflection.sample(460, seconds: 3).isEmpty)
        precondition(reflection.sample(820, seconds: 1.6) == [false])
        precondition(reflection.sample(85, seconds: 1.6) == [true], "Recheck a reflection without the torch.")
        precondition(reflection.sample(820, seconds: 6).isEmpty, "The same reflection must not trigger more switches.")
        precondition(reflection.sample(1200, seconds: 1.6) == [false])

        var interrupted = Scene()
        precondition(interrupted.sample(500, seconds: 1).isEmpty)
        precondition(interrupted.sample(90, seconds: 0.4).isEmpty)
        precondition(interrupted.sample(nil, seconds: 1).isEmpty)
        precondition(interrupted.sample(90, seconds: 0.4).isEmpty, "Missing exposure data resets the evidence.")
        precondition(interrupted.sample(90, seconds: 0.6) == [true])
        print("Automatic torch: darkness, sustained light, reflections, and missing estimates passed.")
    }
}
