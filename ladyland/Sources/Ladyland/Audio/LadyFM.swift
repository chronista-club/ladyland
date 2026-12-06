import AVFoundation

final class LadyFM: BuiltinSynthAU, @unchecked Sendable {
    static let componentSubType: OSType = 0x6C64666D // ldfm
    static let componentManufacturer: OSType = 0x4348524E // CHRN
    static let displayName = "Lady FM"
    override class var flavor: SynthFlavor { .fm }
    static var registeredDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
            componentSubType: componentSubType, componentManufacturer: componentManufacturer,
            componentFlags: 0, componentFlagsMask: 0)
    }
    static var catalogEntry: InstrumentComponent {
        InstrumentComponent(name: displayName, manufacturer: "", description: registeredDescription)
    }
    static func register() {
        AUAudioUnit.registerSubclass(LadyFM.self, as: registeredDescription, name: displayName, version: 1)
    }
}
