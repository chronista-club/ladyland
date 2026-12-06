import AppKit
import AVFoundation
import BuiltinDSP
import SwiftUI

/// AU/state/UI ownership stays here. The two RT blocks capture only the opaque
/// kernel pointer, whose lifetime is the AU lifetime (as required by AU hosts).
class BuiltinSynthAU: AUAudioUnit, EngineRateFollowing, RenderMetered, @unchecked Sendable {
    class var flavor: SynthFlavor { .analog }
    let kernel: OpaquePointer
    private let bus: AUAudioUnitBus
    private var buses: AUAudioUnitBusArray!
    private var parameters: AUParameterTree!
    private var selectedPreset = 0
    private var changeTimer: DispatchSourceTimer?
    private var observedRevision: UInt64 = 0
    private var drainedAt: UInt64 = 0
    var onStateChanged: (() -> Void)?

    var synthFlavor: SynthFlavor { type(of: self).flavor }
    var title: String { synthFlavor == .analog ? LadySynth.displayName : LadyFM.displayName }
    var parameterIDs: [SynthParameter] { SynthParameter.exposed(for: synthFlavor) }
    var presets: [SynthPreset] { SynthPreset.factory(synthFlavor) }

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        bus = try AUAudioUnitBus(format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
        kernel = LLSynthCreate(componentDescription.componentSubType == LadyFM.componentSubType ? 1 : 0)!
        try super.init(componentDescription: componentDescription, options: options)
        buses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [bus])
        let children = parameterIDs.map { id -> AUParameter in
            let spec = id.spec
            return AUParameterTree.createParameter(withIdentifier: spec.id, name: spec.english,
                address: AUParameterAddress(id.rawValue), min: spec.range.lowerBound, max: spec.range.upperBound,
                unit: spec.choices == nil ? spec.unit : .indexed, unitName: nil,
                flags: [.flag_IsReadable, .flag_IsWritable, .flag_CanRamp],
                valueStrings: spec.choices, dependentParameters: nil)
        }
        parameters = AUParameterTree.createTree(withChildren: children)
        let pointer = kernel
        parameters.implementorValueObserver = { parameter, value in
            LLSynthSetParameter(pointer, UInt32(parameter.address), value)
        }
        parameters.implementorValueProvider = { parameter in
            LLSynthParameter(pointer, UInt32(parameter.address))
        }
        applyPreset(0)
        LLSynthPrimeParameters(kernel)
        // Host automation may call the parameter observer from RT. Notify the
        // persistence layer on main, coalescing edits without allocating in RT.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.flushStateChanges() }
        timer.resume()
        changeTimer = timer
    }

    deinit {
        changeTimer?.cancel()
        LLSynthDestroy(kernel)
    }

    override var outputBusses: AUAudioUnitBusArray { buses }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set { /* The instrument owns its stable parameter schema. */ }
    }
    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        refreshEngineRate()
    }
    func refreshEngineRate() { LLSynthSetRate(kernel, bus.format.sampleRate) }
    func silenceForRateChange() { LLSynthSilence(kernel) }
    var engineRate: Double { LLSynthRate(kernel) }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        let pointer = kernel
        return { time, _, count, bytes in
            LLSynthMIDI(pointer, time, UInt32(clamping: count), bytes)
        }
    }
    override var internalRenderBlock: AUInternalRenderBlock {
        let pointer = kernel
        let metering: Int32 = RenderMetering.enabled ? 1 : 0
        return { _, timestamp, frames, _, output, events, _ in
            LLSynthRender(pointer, frames, output, timestamp.pointee.mSampleTime, events, metering)
        }
    }

    struct VoiceState: Equatable, Identifiable {
        let id: Int
        let channel: Int
        let note: UInt8
        let velocity: Double
        let bend: Double
        let pressure: Double
        let timbre: Double
        let envelope: Double
        let isOn: Bool
        let sustained: Bool
        let bendSemitones: Double
        var isAudible: Bool { isOn || envelope > 0.0001 }
        var bentSemitones: Double { Double(note) + bendSemitones }
    }
    func voiceStates() -> [VoiceState] {
        (0..<16).map { index in
            let v = LLSynthVoice(kernel, Int32(index))
            return VoiceState(id: index, channel: Int(v.channel) + 1, note: UInt8(clamping: v.note),
                velocity: v.velocity, bend: v.bend, pressure: v.pressure, timbre: v.timbre,
                envelope: v.envelope, isOn: v.on != 0, sustained: v.sustained != 0,
                bendSemitones: v.semitones)
        }
    }

    func value(_ id: SynthParameter) -> Float { LLSynthParameter(kernel, UInt32(id.rawValue)) }
    /// UI edits go through the same AUParameter as ROTO and Story automation.
    func setValue(_ id: SynthParameter, _ value: Float) {
        guard value.isFinite else { return }
        parameters.parameter(withAddress: AUParameterAddress(id.rawValue))?.value = value
        flushStateChanges()
    }
    func flushStateChanges() {
        let revision = LLSynthRevision(kernel)
        guard revision != observedRevision else { return }
        observedRevision = revision
        onStateChanged?()
    }
    override var factoryPresets: [AUAudioUnitPreset]? {
        presets.enumerated().map { index, definition in
            let preset = AUAudioUnitPreset(); preset.number = index; preset.name = definition.name
            return preset
        }
    }
    override var currentPreset: AUAudioUnitPreset? {
        get { factoryPresets?.first { $0.number == selectedPreset } }
        set {
            guard let number = newValue?.number, presets.indices.contains(number) else { return }
            applyPreset(number)
        }
    }
    func applyPreset(_ number: Int) {
        guard presets.indices.contains(number) else { return }
        selectedPreset = number
        let preset = presets[number]
        for id in parameterIDs {
            parameters.parameter(withAddress: AUParameterAddress(id.rawValue))?.value = preset.value(id)
        }
        observedRevision = LLSynthRevision(kernel)
        onStateChanged?()
    }
    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state["builtinSynthVersion"] = 1
            state["builtinSynthPreset"] = selectedPreset
            state["builtinSynthParameters"] = Dictionary(uniqueKeysWithValues: parameterIDs.map { ($0.spec.id, value($0)) })
            return state
        }
        set {
            super.fullState = newValue
            guard let state = newValue else { return }
            if let preset = state["builtinSynthPreset"] as? Int, presets.indices.contains(preset) {
                selectedPreset = preset
            }
            if let values = state["builtinSynthParameters"] as? [String: NSNumber] {
                for id in parameterIDs {
                    if let value = values[id.spec.id], value.floatValue.isFinite {
                        parameters.parameter(withAddress: AUParameterAddress(id.rawValue))?.value = value.floatValue
                    }
                }
            }
            observedRevision = LLSynthRevision(kernel)
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            let controller: NSViewController
            if let fm = self as? LadyFM {
                let host = NSHostingController(rootView: ThemedRoot { LadyFMView(synth: fm) })
                host.sizingOptions = []; controller = host
            } else {
                let host = NSHostingController(rootView: ThemedRoot { BuiltinSynthView(synth: self) })
                host.sizingOptions = []; controller = host
            }
            controller.preferredContentSize = NSSize(width: 440, height: 620)
            completionHandler(controller)
        }
    }
    var meteredName: String { synthFlavor == .analog ? "synth" : "fm" }
    func drainRenderStats() -> RenderStats? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let stats = LLSynthDrainMeter(kernel)
        let since = drainedAt; drainedAt = now
        guard stats.calls > 0 else { return nil }
        return RenderStats(calls: stats.calls, totalNs: stats.totalNs, maxNs: stats.maxNs,
            frameCount: stats.frameCount, sampleRate: engineRate, frames: stats.frames,
            elapsedNs: since > 0 ? now - since : 0)
    }
}
