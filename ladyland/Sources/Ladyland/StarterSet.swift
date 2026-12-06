import AVFoundation
import RotoKit
import StoryKit

@MainActor
enum StarterSet {
    struct Track {
        let component: InstrumentComponent
        let name: String
        let preset: Int?
        let gain: Float
        let color: UInt8
    }

    static let tracks: [Track] = [
        .init(component: LadyFM.catalogEntry, name: "E.Piano", preset: 0, gain: 0.78, color: Roto.Color.azure),
        .init(component: LadySynth.catalogEntry, name: "Warm Pad", preset: 0, gain: 0.68, color: Roto.Color.green),
        .init(component: LadySynth.catalogEntry, name: "Sub Bass", preset: 1, gain: 0.75, color: Roto.Color.blue),
        .init(component: LadySampler.catalogEntry, name: "Drums", preset: nil, gain: 0.82, color: Roto.Color.red),
    ]
    static let selectedTrack = 0
    static let padCutoffKnob = 0

    static let story: StoryDocument = {
        let length = 4 * StoryDocument.beatsPerBar
        // Am9 • Fmaj7 • Cmaj9 • G6/9
        let chords: [[UInt8]] = [[55, 59, 60, 64], [53, 57, 60, 64], [55, 59, 62, 64], [55, 57, 59, 64]]
        let roots: [UInt8] = [45, 41, 36, 43]
        let piano = chords.enumerated().flatMap { bar, chord in
            let beat = Double(bar) * 4
            return [
                note(beat, 0.65, chord[3] + 12, 81),
                note(beat + 0.75, 0.4, chord[1] + 12, 67),
                note(beat + 1.5, 0.9, chord[2] + 12, 76),
                note(beat + 3, 0.35, chord[0] + 12, 69),
                note(beat + 3.5, 0.35, chord[1] + 12, 73),
            ]
        }
        let pad = chords.enumerated().flatMap { bar, chord in
            chord.map { note(Double(bar) * 4, 3.85, $0, 54) }
        }
        let bass = roots.enumerated().flatMap { bar, root in
            let beat = Double(bar) * 4
            return [
                note(beat, 0.85, root, 92),
                note(beat + 1.5, 0.35, root + 12, 71),
                note(beat + 2, 0.95, root, 85),
                note(beat + 3.25, 0.5, root + 7, 79),
            ]
        }

        // LadySampler maps the upper row first. Invert its mapping to get each kit pad's note.
        let drumNotes = LadySampler.padTriggerNotes.compactMap { note in
            LadySampler.padIndex(forNote: note).map { (pad: $0, note: UInt8(note)) }
        }.sorted { $0.pad < $1.pad }.map(\.note)
        let drums = (0..<4).flatMap { bar in
            let beat = Double(bar) * 4
            var hits = (0..<4).map { note(beat + Double($0), 0.125, drumNotes[0], 100) }
            hits += [1.0, 3.0].map { note(beat + $0, 0.125, drumNotes[2], 87) }
            hits += (0..<8).map {
                note(beat + Double($0) / 2, 0.125, drumNotes[4], $0.isMultiple(of: 2) ? 53 : 65)
            }
            hits.append(note(beat + 1.75, 0.125, drumNotes[1], 55))
            hits.append(note(beat + 3, 0.125, drumNotes[3], 67))
            hits.append(note(beat + 3.5, 0.125, drumNotes[5], 61))
            if bar == 0 { hits.append(note(beat, 0.125, drumNotes[7], 72)) }
            if bar == 3 { hits.append(note(beat + 3.75, 0.125, drumNotes[6], 76)) }
            return hits
        }

        let patterns = [
            Pattern(id: "starter-piano", name: "E.Piano Riff", trackIndex: 0, lengthBeats: length, kind: .midi(notes: piano)),
            Pattern(id: "starter-pad", name: "Warm Pad Chords", trackIndex: 1, lengthBeats: length, kind: .midi(notes: pad)),
            Pattern(id: "starter-bass", name: "Sub Bass Groove", trackIndex: 2, lengthBeats: length, kind: .midi(notes: bass)),
            Pattern(id: "starter-drums", name: "Four on the Floor", trackIndex: 3, lengthBeats: length, kind: .midi(notes: drums)),
            Pattern(id: "starter-cutoff", name: "Pad Cutoff", trackIndex: 1, lengthBeats: length,
                    kind: .parametric(rule: .init(knob: padCutoffKnob, minValue: 0.06, maxValue: 0.13, steps: 0), points: [])),
        ]
        return StoryDocument(patterns: patterns, steps: [.init(id: "starter-main", patternID: patterns[0].id)],
            overrides: patterns.dropFirst().map {
                .init(id: "layer-\($0.id)", startBeat: 0, lengthBeats: length, overridePatternID: $0.id, mode: .layer)
            })
    }()

    private static func note(_ beat: Double, _ duration: Double, _ pitch: UInt8, _ velocity: UInt8) -> MIDINoteEvent {
        .init(beat: beat, durationBeats: duration, note: pitch, velocity: velocity)
    }
}
