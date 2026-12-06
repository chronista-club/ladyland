// mem_1ChmJKa3ZTvpBFo4fE2drs
import AVFoundation
import Testing
@testable import Ladyland

struct BuiltinInstrumentsTests {
    func midi(_ au: AUAudioUnit, _ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { au.scheduleMIDIEventBlock?(AUEventSampleTimeImmediate, 0, bytes.count, $0.baseAddress!) }
    }

    func render(_ au: AUAudioUnit, frames: Int = 512, time: Double = 0) throws -> [Float] {
        let buffer = AVAudioPCMBuffer(pcmFormat: au.outputBusses[0].format, frameCapacity: UInt32(frames))!
        buffer.frameLength = UInt32(frames)
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = time
        #expect(au.internalRenderBlock(&flags, &timestamp, UInt32(frames), 0,
                                      buffer.mutableAudioBufferList, nil, nil) == noErr)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames))
    }

    @Test func polyphonicChord() throws {
        let synth = try LadySynth(componentDescription: LadySynth.registeredDescription)
        for note: UInt8 in [60, 64, 67] { midi(synth, [0x90, note, 100]) }
        let samples = try render(synth)
        #expect(synth.voiceStates().filter(\.isOn).count == 3)
        #expect(samples.contains { abs($0) > 0.001 })
        midi(synth, [0xA0, 64, 100])
        _ = try render(synth)
        #expect(synth.voiceStates().filter { $0.isOn && $0.pressure > 0 }.map(\.note) == [64])
        midi(synth, [0xB0, 64, 127])
        for note: UInt8 in [60, 64, 67] { midi(synth, [0x80, note, 0]) }
        _ = try render(synth)
        #expect(synth.voiceStates().filter(\.isOn).count == 3)
        midi(synth, [0xB0, 64, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().filter(\.isOn).isEmpty)
    }

    @Test func exposedPresetsAndParameters() throws {
        let synth = try LadySynth(componentDescription: LadySynth.registeredDescription)
        #expect((synth.parameterTree?.allParameters.count ?? 0) >= 12)
        #expect((synth.factoryPresets?.count ?? 0) >= 6)
    }

    @MainActor @Test func catalogContainsFM() {
        #expect(InstrumentRack().catalog.contains { $0.name == "Lady FM" })
    }

    func make(_ fm: Bool) throws -> BuiltinSynthAU {
        if fm { return try LadyFM(componentDescription: LadyFM.registeredDescription) }
        return try LadySynth(componentDescription: LadySynth.registeredDescription)
    }

    @Test(arguments: [false, true]) func polyAndMPE(fm: Bool) throws {
        let synth = try make(fm)
        for note: UInt8 in [60, 64, 67] { midi(synth, [0x90, note, 100]) }
        midi(synth, [0x91, 72, 80]); midi(synth, [0x92, 76, 90])
        midi(synth, [0xE0, 0, 96]) // master +1 semitone, ordinary ch1 bend
        midi(synth, [0xE1, 0, 96]) // member +24 semitones, plus master
        midi(synth, [0xD1, 100]); midi(synth, [0xB2, 74, 120])
        midi(synth, [0xA0, 64, 75])
        _ = try render(synth)
        let voices = synth.voiceStates().filter(\.isOn)
        #expect(voices.count == 5)
        #expect(voices.filter { $0.channel == 1 }.allSatisfy { abs($0.bendSemitones - 1) < 0.001 })
        #expect(voices.first { $0.channel == 2 }?.bendSemitones == 25)
        #expect(voices.first { $0.channel == 3 }?.bendSemitones == 1)
        #expect(voices.first { $0.note == 64 }?.pressure == 75.0 / 127)
        #expect(voices.first { $0.note == 60 }?.pressure == 0)
        #expect(voices.first { $0.channel == 2 }?.pressure == 100.0 / 127)
        #expect(voices.first { $0.channel == 3 }?.timbre == 120.0 / 127)
        // Channel pressure/CC74 reaches every ordinary voice, not the members.
        midi(synth, [0xD0, 50]); midi(synth, [0xB0, 74, 30])
        _ = try render(synth)
        #expect(synth.voiceStates().filter { $0.isOn && $0.channel == 1 }.allSatisfy {
            $0.pressure == 50.0 / 127 && $0.timbre == 30.0 / 127
        })
        #expect(synth.voiceStates().first { $0.isOn && $0.channel == 2 }?.pressure == 100.0 / 127)
    }

    @Test(arguments: [false, true]) func allocationAndPedal(fm: Bool) throws {
        let synth = try make(fm)
        for note in 48..<64 { midi(synth, [0x90, UInt8(note), 100]) }
        _ = try render(synth)
        #expect(synth.voiceStates().filter(\.isOn).count == 16)
        midi(synth, [0x80, 55, 0])
        midi(synth, [0x90, 80, 100])
        _ = try render(synth)
        #expect(Set(synth.voiceStates().filter(\.isOn).map(\.note)) == Set((48..<64).filter { $0 != 55 }.map(UInt8.init) + [80]))
        midi(synth, [0x90, 81, 100])
        _ = try render(synth)
        #expect(!synth.voiceStates().contains { $0.isOn && $0.note == 48 })
        midi(synth, [0xB0, 64, 127])
        midi(synth, [0x80, 81, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().first { $0.note == 81 }?.sustained == true)
        midi(synth, [0xB0, 64, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().first { $0.note == 81 }?.isOn == false)
        midi(synth, [0xB0, 64, 127]); midi(synth, [0xB0, 123, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().allSatisfy { !$0.isOn && !$0.sustained })
        midi(synth, [0x90, 60, 100]); midi(synth, [0xB0, 120, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().allSatisfy { !$0.isOn })
    }

    @Test(arguments: [false, true]) func presetsRenderAndRoundTrip(fm: Bool) throws {
        let synth = try make(fm)
        let presets = try #require(synth.factoryPresets)
        #expect(presets.count >= 6)
        for preset in presets {
            synth.currentPreset = preset
            for note: UInt8 in [48, 60, 64, 67, 72] { midi(synth, [0x90, note, 120]) }
            var energy: Float = 0
            for _ in 0..<20 {
                let samples = try render(synth)
                #expect(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
                energy += samples.reduce(0) { $0 + $1*$1 }
            }
            #expect(energy > 0.01, "\(preset.name) must sound")
            synth.setValue(.expression, 0.37)
            let state = try #require(synth.fullState)
            // Use the actual plist serialization path used by session snapshots.
            let encoded = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
            let restored = try make(fm)
            restored.fullState = try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any]
            #expect(restored.currentPreset?.number == preset.number)
            for id in synth.parameterIDs { #expect(abs(restored.value(id) - synth.value(id)) < 0.0001) }
            midi(synth, [0xB0, 120, 0])
            _ = try render(synth, frames: 44100)
        }
    }

    @MainActor @Test(arguments: [false, true]) func processLoadingAndStateNotification(fm: Bool) async throws {
        let desc = fm ? LadyFM.registeredDescription : LadySynth.registeredDescription
        let rack = InstrumentRack()
        let component = try #require(rack.catalog.first { $0.name == (fm ? LadyFM.displayName : LadySynth.displayName) })
        #expect(AudioUnitLoading.options(for: desc, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"], outOfProcessRequired: true).isEmpty)
        let unit = try await AVAudioUnit.instantiate(with: desc, options: AudioUnitLoading.options(for: desc, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"]))
        #expect(unit.auAudioUnit is BuiltinSynthAU)
        try await rack.load(component, into: rack.slots[0])
        let synth = try #require(rack.slots[0].audioUnit?.auAudioUnit as? BuiltinSynthAU)
        var changes = 0
        rack.onInstrumentStateChanged = { changes += 1 }
        synth.setValue(.level, 0.2)
        try await Task.sleep(for: .milliseconds(150))
        #expect(changes > 0)
        changes = 0
        synth.currentPreset = synth.factoryPresets?[1]
        try await Task.sleep(for: .milliseconds(150))
        #expect(changes > 0)
        changes = 0
        synth.parameterTree?.parameter(withAddress: AUParameterAddress(SynthParameter.level.rawValue))?.value = 0.4
        // The main-queue poll and its save task can be delayed by other AU
        // integration tests. Await the observable notification, with a bound.
        for _ in 0..<100 where changes == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(changes > 0, "Host automation must also persist while the editor stays open")
    }

    @Test(arguments: [false, true]) func rateAndExtremeParameters(fm: Bool) throws {
        let synth = try make(fm)
        for rate: Double in [44100, 48000, 192000] {
            try synth.outputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
            synth.refreshEngineRate()
            #expect(synth.engineRate == rate)
            for id in synth.parameterIDs { synth.setValue(id, id.spec.range.upperBound) }
            for note: UInt8 in [0, 60, 100, 127] { midi(synth, [0x90, note, 127]) }
            midi(synth, [0xE0, 127, 127]); midi(synth, [0xD0, 127])
            for _ in 0..<5 { #expect(try render(synth, frames: 2048).allSatisfy { $0.isFinite && abs($0) <= 1 }) }
            synth.setValue(.level, .nan)
            synth.setValue(.attack, -.infinity)
            #expect(synth.value(.level).isFinite && synth.value(.attack) > 0)
            synth.silenceForRateChange()
            _ = try render(synth)
            #expect(synth.voiceStates().allSatisfy { !$0.isOn })
        }
    }

    @Test func scheduledMIDITimingAndOverflow() throws {
        let synth = try make(false)
        [UInt8(0x90), 60, 100].withUnsafeBufferPointer {
            synth.scheduleMIDIEventBlock?(256, 0, 3, $0.baseAddress!)
        }
        let samples = try render(synth, frames: 512)
        #expect(samples.prefix(256).allSatisfy { $0 == 0 })
        #expect(samples.suffix(200).contains { abs($0) > 0.00001 })
        for _ in 0..<1200 { midi(synth, [0xD0, 80]) }
        midi(synth, [0x80, 60, 0])
        _ = try render(synth)
        #expect(synth.voiceStates().allSatisfy { !$0.isOn })
    }

    @Test(arguments: [false, true]) func newNotesAfterRateChangeSurvive(fm: Bool) throws {
        let synth = try make(fm)
        midi(synth, [0x90, 48, 100])
        _ = try render(synth)
        // Also cancel an old scheduled note that has not reached render yet.
        [UInt8(0x90), 55, 100].withUnsafeBufferPointer {
            synth.scheduleMIDIEventBlock?(10000, 0, 3, $0.baseAddress!)
        }
        synth.silenceForRateChange()
        midi(synth, [0x90, 72, 100])
        _ = try render(synth)
        #expect(synth.voiceStates().filter(\.isOn).map(\.note) == [72])
    }

    @Test(arguments: [false, true]) func midiBatchAndRelativeOffset(fm: Bool) throws {
        let synth = try make(fm)
        let chord: [UInt8] = [0x90, 60, 100, 0x90, 64, 100, 0x90, 67, 100]
        chord.withUnsafeBufferPointer {
            synth.scheduleMIDIEventBlock?(AUEventSampleTimeImmediate + 256, 0, chord.count, $0.baseAddress!)
        }
        let samples = try render(synth, frames: 512, time: 2048)
        #expect(samples.prefix(256).allSatisfy { $0 == 0 })
        #expect(samples.suffix(200).contains { abs($0) > 0.00001 })
        #expect(Set(synth.voiceStates().filter(\.isOn).map(\.note)) == [60, 64, 67])
        let delayed = try make(fm)
        chord.withUnsafeBufferPointer {
            delayed.scheduleMIDIEventBlock?(AUEventSampleTimeImmediate + 256, 0, chord.count, $0.baseAddress!)
        }
        #expect(try render(delayed, frames: 128, time: 1024).allSatisfy { $0 == 0 })
        #expect(try render(delayed, frames: 128, time: 1152).allSatisfy { $0 == 0 })
        #expect(try render(delayed, frames: 128, time: 1280).contains { abs($0) > 0.00001 })
        #expect(Set(delayed.voiceStates().filter(\.isOn).map(\.note)) == [60, 64, 67])
    }

    @Test func variablePulseHasNoDC() throws {
        let synth = try make(false)
        for (id, value): (SynthParameter, Float) in [(.wave, 1), (.pulse, 0.05), (.sub, 0),
            (.drive, 0), (.chorus, 0), (.cutoff, 5000), (.filterEnv, 0), (.keyTrack, 0),
            (.attack, 0.002), (.sustain, 1), (.decay, 0.01), (.expression, 0), (.vibrato, 0)] {
            synth.setValue(id, value)
        }
        midi(synth, [0x90, 60, 100])
        _ = try render(synth, frames: 44100)
        let samples = try render(synth, frames: 44100)
        let mean = samples.reduce(0, +) / Float(samples.count)
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        #expect(abs(mean) < rms * 0.05, "Pulse width must not consume headroom as DC")
    }

    @Test func firstPianoNoteUsesItsPresetAttack() throws {
        let synth = try make(true)
        #expect(synth.value(.attack) == 0.003)
        midi(synth, [0x90, 60, 100])
        _ = try render(synth, frames: 256)
        #expect(synth.voiceStates().first { $0.isOn }!.envelope > 0.9,
                "The first piano note must use the 3ms preset, not smooth from the 80ms pad default")
    }

    @Test func starterKitLoadsAllPads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = try LadySampler(componentDescription: LadySampler.registeredDescription)
        var changes = 0
        sampler.onSamplesChanged = { changes += 1 }
        try sampler.loadStarterKit(in: directory)
        #expect(changes == 1)
        #expect(sampler.padStates().allSatisfy { $0.readiness == .ready })
        for pad in 0..<8 {
            sampler.stopAll()
            midi(sampler, [0x90, UInt8(pad < 4 ? 40 + pad : 32 + pad), 100])
            #expect(try render(sampler).contains { abs($0) > 0.001 })
        }
        let first = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
        #expect(first.count == 8)
        let contents = try first.map { try Data(contentsOf: $0) }
        try sampler.loadStarterKit(in: directory)
        #expect(try first.map { try Data(contentsOf: $0) } == contents)
        let restored = try LadySampler(componentDescription: LadySampler.registeredDescription)
        restored.fullState = sampler.fullState
        #expect(restored.padStates().allSatisfy { $0.readiness == .ready })
        // Drums must retrigger during the tail, not alternate between play/pause.
        midi(restored, [0x90, 40, 100])
        _ = try render(restored, frames: 2048)
        midi(restored, [0x90, 40, 100])
        #expect(restored.padStates()[0].isPlaying)
        #expect(restored.padStates()[0].position == 0)
        #expect(try render(restored).contains { abs($0) > 0.001 })
        // Explicit file loading keeps the established clip Play/Pause behavior.
        try restored.loadSample(slot: 0, url: first.first { $0.lastPathComponent == "Kick.wav" }!)
        midi(restored, [0x90, 40, 100]); _ = try render(restored)
        midi(restored, [0x90, 40, 100])
        #expect(!restored.padStates()[0].isPlaying)
    }
}
