// Lady MPE keeps its component identity so existing sessions still restore.
import AVFoundation

final class LadySynth: BuiltinSynthAU, @unchecked Sendable {
    static let componentSubType: OSType = 0x6C647973 // ldys
    static let componentManufacturer: OSType = 0x4348524E // CHRN
    static let displayName = "Lady MPE"
    static let bendRangeSemitones = 48.0
    override class var flavor: SynthFlavor { .analog }
    static var registeredDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
            componentSubType: componentSubType, componentManufacturer: componentManufacturer,
            componentFlags: 0, componentFlagsMask: 0)
    }
    static var catalogEntry: InstrumentComponent {
        InstrumentComponent(name: displayName, manufacturer: "", description: registeredDescription)
    }
    static func register() {
        AUAudioUnit.registerSubclass(LadySynth.self, as: registeredDescription, name: displayName, version: 2)
    }
}
