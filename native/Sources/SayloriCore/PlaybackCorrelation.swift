import Foundation
import Accelerate

/// Retain only bounded histories of eight log-energy bands. Feature extraction
/// is serialized by PreviewAudioGate, including reuse of the FFT work buffers.
final class PlaybackCorrelation {
    typealias Bands = SIMD8<Double>
    struct Bin {
        let time: Double
        let bands: Bands
    }

    private var system: [Bin] = []
    private var microphone: [Bin] = []
    private let transform = vDSP_DFT_zop_CreateSetup(nil, 512, .FORWARD)!
    private let window = (0..<320).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / 319)) }
    private let ranges = [5..<10, 10..<16, 16..<26, 26..<38, 38..<58, 58..<83, 83..<115, 115..<160]
    private var real = [Float](repeating: 0, count: 512)
    private let imag = [Float](repeating: 0, count: 512)
    private var outReal = [Float](repeating: 0, count: 512)
    private var outImag = [Float](repeating: 0, count: 512)

    deinit { vDSP_DFT_DestroySetup(transform) }

    func observeSystem(_ data: Data, end: Double) {
        features(data, end: end) { Self.append($0, to: &system) }
    }

    func observeMicrophone(_ data: Data, end: Double) -> Comparison {
        features(data, end: end) { Self.append($0, to: &microphone) }
        // These value snapshots share their buffers until either writer
        // appends. A slow lag search never holds the system sender's lock.
        return Comparison(system: system, microphone: microphone.suffix(56))
    }

    struct Comparison {
        let system: [Bin]
        let microphone: ArraySlice<Bin>

        func score() -> Double {
            guard microphone.count >= 40, system.count >= 40, let first = system.first else { return 0 }
            var best = 0.0
            for lag in -50...70 {
                var sumX = Bands.zero, sumY = Bands.zero
                var xx = Bands.zero, yy = Bands.zero, xy = Bands.zero
                var n = 0.0
                for m in microphone {
                    let time = m.time - Double(lag) * 0.01
                    let index = Int(((time - first.time) / 0.02).rounded())
                    guard system.indices.contains(index), abs(system[index].time - time) < 0.021 else { continue }
                    let x = system[index].bands, y = m.bands
                    sumX += x
                    sumY += y
                    xx += x * x
                    yy += y * y
                    xy += x * y
                    n += 1
                }
                guard n >= 40 else { continue }
                // Use the strongest six of eight bands without allocating or
                // sorting a score array at each lag. Require at least four.
                var count = 0, total = 0.0
                var weakest = Double.infinity, second = Double.infinity
                for b in 0..<Bands.scalarCount {
                    let vx = xx[b] - sumX[b] * sumX[b] / n
                    let vy = yy[b] - sumY[b] * sumY[b] / n
                    guard vx / n > 0.04, vy / n > 0.04 else { continue }
                    let score = (xy[b] - sumX[b] * sumY[b] / n) / sqrt(vx * vy)
                    second = min(second, max(weakest, score))
                    weakest = min(weakest, score)
                    total += score
                    count += 1
                }
                guard count >= 4 else { continue }
                if count > 6 { total -= weakest }
                if count > 7 { total -= second }
                best = max(best, total / Double(min(6, count)))
            }
            return min(1, max(0, best))
        }
    }

    private func features(_ data: Data, end: Double, emit: (Bin) -> Void) {
        let duration = Double(data.count) / 32000
        // Reuse allocated storage without retaining the last window of
        // waveform samples or its invertible transform between packets.
        defer {
            vDSP_vclr(&real, 1, 512)
            vDSP_vclr(&outReal, 1, 512)
            vDSP_vclr(&outImag, 1, 512)
        }
        data.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - 639, by: 640) {
                for i in 0..<320 {
                    let sample = bytes.loadUnaligned(fromByteOffset: offset + i * 2, as: Int16.self)
                    real[i] = Float(sample) / 32768 * window[i]
                }
                vDSP_DFT_Execute(transform, real, imag, &outReal, &outImag)
                var bands = Bands.zero
                for b in ranges.indices {
                    let range = ranges[b]
                    var energy = 0.0
                    for i in range { energy += Double(outReal[i] * outReal[i] + outImag[i] * outImag[i]) }
                    bands[b] = log(max(1e-10, energy / Double(range.count)))
                }
                emit(Bin(time: end - duration + Double(offset + 640) / 32000, bands: bands))
            }
        }
    }

    private static func append(_ value: Bin, to bins: inout [Bin]) {
        if let last = bins.last, abs(value.time - last.time - 0.02) > 0.15 {
            bins.removeAll(keepingCapacity: true)
        }
        bins.append(value)
        if bins.count > 250 { bins.removeFirst(bins.count - 200) }
    }
}
