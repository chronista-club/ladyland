import Foundation

/// Original, deterministic drum synthesis. No downloads, bundled samples, or
/// third-party sample licences; generated PCM16 WAVs use the sampler's URL state.
enum StarterDrumKit {
    static let names = ["Kick", "Rim", "Snare", "Clap", "Closed Hat", "Open Hat", "Low Tom", "Cymbal"]
    static let sampleRate = 48000
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ladyland/starter-kit", isDirectory: true)
    }

    static func generate(in directory: URL = defaultDirectory) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try names.indices.map { pad in
            let url = directory.appendingPathComponent(names[pad]).appendingPathExtension("wav")
            let data = wav(pad: pad)
            // Reuse exactly matching content, repair truncated/stale files.
            if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
            return url
        }
    }

    private static func wav(pad: Int) -> Data {
        let duration = [0.65, 0.18, 0.55, 0.42, 0.16, 0.8, 0.7, 1.8][pad]
        let count = Int(duration * Double(sampleRate))
        var samples = [Double](repeating: 0, count: count)
        var seed = UInt32(0x4c414459) &+ UInt32(pad) &* 7919
        var phase = 0.0
        var lowNoise = 0.0
        var bandNoise = 0.0
        let metalFrequencies = [331.0, 487.0, 683.0, 937.0, 1237.0, 1711.0]
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            seed = 1664525 &* seed &+ 1013904223
            let noise = Double(seed) / Double(UInt32.max) * 2 - 1
            lowNoise += 0.12 * (noise - lowNoise)
            let highNoise = noise - lowNoise
            bandNoise += 0.45 * (highNoise - bandNoise)
            var value = 0.0
            switch pad {
            case 0:
                let frequency = 46 + 125 * exp(-t * 42)
                phase += 2 * .pi * frequency / Double(sampleRate)
                value = sin(phase) * exp(-t * 8) + highNoise * exp(-t * 250) * 0.16
            case 1:
                value = (sin(2 * .pi * 1780 * t) + 0.65 * sin(2 * .pi * 2970 * t)) * exp(-t * 65)
                    + bandNoise * exp(-t * 130) * 0.3
            case 2:
                phase += 2 * .pi * (165 + 60 * exp(-t * 40)) / Double(sampleRate)
                value = sin(phase) * exp(-t * 21) * 0.55 + bandNoise * exp(-t * 14) * 1.5
            case 3:
                var envelope = 0.0
                for onset in [0.0, 0.011, 0.023, 0.036] where t >= onset {
                    envelope += exp(-(t - onset) * (onset < 0.03 ? 180 : 20))
                }
                value = bandNoise * envelope
            case 4, 5, 7:
                var metal = 0.0
                for frequency in metalFrequencies {
                    metal += sin(2 * .pi * frequency * t) >= 0 ? 1 : -1
                }
                metal /= Double(metalFrequencies.count)
                let decay = pad == 4 ? 42.0 : (pad == 5 ? 9.0 : 3.8)
                value = (highNoise * 0.8 + metal * 0.35) * exp(-t * decay)
                if pad == 7 { value += bandNoise * exp(-t * 17) * 0.4 }
            default:
                phase += 2 * .pi * (78 + 65 * exp(-t * 28)) / Double(sampleRate)
                value = (sin(phase) + 0.25 * sin(phase * 1.61)) * exp(-t * 8)
                    + bandNoise * exp(-t * 80) * 0.1
            }
            let attack = min(1, t / 0.0004)
            let tail = min(1, (duration - t) / 0.012)
            samples[i] = tanh(value * 1.2) * attack * tail
        }
        let peak = max(0.001, samples.reduce(0) { max($0, abs($1)) })
        var data = Data()
        data.reserveCapacity(44 + count * 2)
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8); word(UInt32(36 + count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8); word(UInt32(16))
        word(UInt16(1)); word(UInt16(1)); word(UInt32(sampleRate))
        word(UInt32(sampleRate * 2)); word(UInt16(2)); word(UInt16(16))
        data.append(contentsOf: "data".utf8); word(UInt32(count * 2))
        for sample in samples { word(Int16((sample / peak * 0.88 * 32767).rounded())) }
        return data
    }
}
