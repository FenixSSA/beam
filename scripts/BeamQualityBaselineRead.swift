// SPDX-License-Identifier: Apache-2.0
import Foundation
import Metal

@main
enum BeamQualityBaselineRead {
    static func main() {
        for (offset, path) in CommandLine.arguments.dropFirst().enumerated() {
            do {
                let reader = try BeamScanStore.Reader(url: URL(fileURLWithPath: path))
                let passes = try reader.capturePasses()
                guard passes.count == 1, passes[0].included,
                      passes[0].blocks == 0..<reader.summary.blockCount else {
                    throw BeamScanStore.StoreError.invalidCaptureHistory
                }
                var count = 0
                var previousTime: Double?
                for block in 0..<reader.summary.blockCount {
                    try reader.readBlock(block) { frame in
                        let time = frame.metadata.timestamp
                        guard previousTime.map({ $0 < time }) ?? true else {
                            throw BeamScanStore.StoreError.damagedBlock(block)
                        }
                        count += 1
                        previousTime = time
                    }
                }
                guard count == reader.summary.frameCount else {
                    throw BeamScanStore.StoreError.invalidIndex
                }
            } catch {
                fputs("Scan \(offset + 1) failed RGB-D validation\n", stderr)
                exit(1)
            }
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            fputs("Metal GPU unavailable for replay\n", stderr)
            exit(1)
        }
        print("Metal available")
    }
}
