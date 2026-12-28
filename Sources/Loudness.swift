import Foundation

// ITU-R BS.1770-5, Annex 1, stereo. Input matches the exporter's 48 kHz PCM.
// Both filter stages retain state across decoder blocks, repeats and picture changes.
struct LoudnessMeter {
    private struct KWeighting {
        private var s1 = 0.0, s2 = 0.0, h1 = 0.0, h2 = 0.0
        mutating func filter(_ x: Double) -> Double {
            let y = 1.53512485958697 * x + s1
            s1 = -2.69169618940638 * x + 1.69065929318241 * y + s2
            s2 = 1.19839281085285 * x - 0.73248077421585 * y
            let z = y + h1
            h1 = -2 * y + 1.99004745483398 * z + h2
            h2 = y - 0.99007225036621 * z
            return z
        }
    }

    private static let step = 4800
    private static let absoluteGate = pow(10.0, (-70 + 0.691) / 10)
    private var left = KWeighting(), right = KWeighting()
    private var samples = 0
    private var sum = 0.0
    private var recent = (0.0, 0.0, 0.0)
    private var blocks = [Double]()

    mutating func consume(_ pcm: UnsafeBufferPointer<Int16>) {
        for i in stride(from: 0, to: pcm.count, by: 2) {
            let l = left.filter(Double(pcm[i]) / 32768)
            let r = right.filter(Double(pcm[i + 1]) / 32768)
            sum += l * l + r * r
            samples += 1
            if samples % Self.step == 0 {
                // 400 ms windows, 75% overlap. Retain energies only, never the track.
                if samples >= 4 * Self.step {
                    let power = (recent.0 + recent.1 + recent.2 + sum) / Double(4 * Self.step)
                    if power > Self.absoluteGate { blocks.append(power) }
                }
                recent = (recent.1, recent.2, sum)
                sum = 0
            }
        }
    }

    var loudness: Double? {
        guard samples > 0 else { return nil }
        if samples < Self.step * 4 {
            // No complete gate exists for a very short export. Estimate from its actual duration.
            let power = (recent.0 + recent.1 + recent.2 + sum) / Double(samples)
            return power > Self.absoluteGate ? -0.691 + 10 * log10(power) : nil
        }
        guard !blocks.isEmpty else { return nil }
        let relativeGate = 0.1 * blocks.reduce(0, +) / Double(blocks.count)
        var energy = 0.0
        var count = 0
        for power in blocks where power > relativeGate {
            energy += power
            count += 1
        }
        guard count > 0 else { return nil }
        return -0.691 + 10 * log10(energy / Double(count))
    }
}
