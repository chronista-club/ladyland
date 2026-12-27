//! ラックの状態 → `RotoVcmContext`。読むだけで、何も変えない。

import AVFoundation
import Foundation
import RotoKit

@MainActor
enum RotoVcmSource {
    /// Story の生成パターンを彫っている間、先頭 7 ノブが指すもの（`ParametricRule.knobPositions` の順）
    static let storyLabels = ["Waveform", "Cycles", "Min", "Max", "Phase", "Skew", "Steps"]

    static func context(
        rack: InstrumentRack, strip: any KnobControllableStrip, page: Int, colors: Roto.Colors,
        storyKnobs: [Double]
    ) -> RotoVcmContext {
        var context = RotoVcmContext()
        context.stripKey = strip.rotoTrackKey
        context.stripName = strip.stripDisplayName ?? ""
        context.page = page
        var story: [Double] = []
        if case .track = strip.stripTarget { story = storyKnobs }
        context.knobs = KnobPages.page(page).enumerated().map { position, ctrl in
            if story.indices.contains(position) {
                let label = storyLabels.indices.contains(position) ? storyLabels[position] : "Story"
                return RotoVcmKnob(
                    ctrl: ctrl, occupied: true, label: label, lcd: label,
                    colorIndex: color(ctrl, in: strip, colors: colors), norm: story[position],
                    valueText: "\(Int((story[position] * 100).rounded())) %")
            }
            return knob(ctrl, in: strip, colors: colors)
        }
        context.pages = pages(of: strip, current: page, colors: colors)
        context.tracks = tracks(in: rack, selected: strip.stripTarget)
        context.hasShortcut = ladyRed(in: strip) != nil
        return context
    }

    // MARK: - 上段

    private static func knob(
        _ ctrl: Int, in strip: any KnobControllableStrip, colors: Roto.Colors
    ) -> RotoVcmKnob {
        guard let mapping = strip.knobMappings.first(where: { $0.knob == ctrl }) else {
            return RotoVcmKnob(ctrl: ctrl)
        }
        let param = strip.parameter(for: mapping)
        let names = [mapping.alias, param?.displayName, mapping.name]
        let fallback = FaceKnobAssignment.ctrlLabel(ctrl)
        return RotoVcmKnob(
            ctrl: ctrl, occupied: true,
            label: KnobLabel.resolve(alias: names[0], live: names[1], remembered: names[2]) ?? fallback,
            lcd: lcd(names, fallback: fallback),
            colorIndex: color(ctrl, in: strip, colors: colors),
            norm: param.flatMap(normalized),
            valueText: param.map { ParameterFormat.text(value: $0.value, unit: $0.unit) } ?? "-",
            lit: param.map { isStepped($0.unit) && $0.value > $0.minValue } ?? false)
    }

    /// パラメータ色 > 席色 > トラックカラー > ページ色
    private static func color(
        _ ctrl: Int, in strip: any KnobControllableStrip, colors: Roto.Colors
    ) -> UInt8 {
        strip.knobMappings.first(where: { $0.knob == ctrl })?.color
            ?? colors.trackCells[strip.rotoTrackKey]?[ctrl]
            ?? strip.rotoColor
            ?? colors.lcdColor(track: strip.rotoTrackKey, page: KnobPages.page(forCC: ctrl) ?? 0)
    }

    static func normalized(_ param: AUParameter) -> Double? {
        let range = Double(param.maxValue) - Double(param.minValue)
        guard range > 0 else { return nil }
        return (Double(param.value) - Double(param.minValue)) / range
    }

    // MARK: - 下段

    /// 割当のあるページ + いま居るページ（空のページへ送っても現在地が一覧から消えない）
    private static func pages(
        of strip: any KnobControllableStrip, current: Int, colors: Roto.Colors
    ) -> [RotoVcmPad] {
        let first = Dictionary(
            strip.knobMappings.compactMap { mapping in KnobPages.page(forCC: mapping.knob).map { ($0, mapping) } },
            uniquingKeysWith: { $0.knob <= $1.knob ? $0 : $1 })
        return (0..<KnobPages.pageCount).filter { first[$0] != nil || $0 == current }.map { page in
            let mapping = first[page]
            let live = mapping.flatMap { strip.parameter(for: $0)?.displayName }
            let name = KnobLabel.resolve(alias: mapping?.alias, live: live, remembered: mapping?.name)
            return RotoVcmPad(
                target: .page(page),
                label: name.map { "P\(page + 1) \($0)" } ?? "P\(page + 1)",
                lcd: "P\(page + 1) " + lcd([mapping?.alias, live, mapping?.name], fallback: ""),
                colorIndex: colors.lcdColor(track: strip.rotoTrackKey, page: page),
                active: page == current)
        }
    }

    /// 稼働トラック + 選択中の席（Track 1–64 → Drum の順）
    private static func tracks(in rack: InstrumentRack, selected: MixStripTarget) -> [RotoVcmPad] {
        (rack.slots + [rack.drumSlot]).compactMap { slot in
            let active = selected == slot.stripTarget
            guard active || AppState.isActiveTrack(slot) else { return nil }
            let fallback = slot === rack.drumSlot ? "DRUM" : "T\(slot.index + 1)"
            let accent = slot.effectivePart.accentRGB
            return RotoVcmPad(
                target: .track(slot.index), label: slot.trackName ?? fallback,
                lcd: lcd([slot.customName, slot.displayName], fallback: fallback),
                colorIndex: slot.rotoColor ?? Roto.Color.closest(
                    red: byte(accent.red), green: byte(accent.green), blue: byte(accent.blue)),
                active: active)
        }
    }

    private static func byte(_ unit: Double) -> UInt8 { UInt8((min(max(unit, 0), 1) * 255).rounded()) }

    /// LCD は印字 ASCII だけ。日本語名しか無いときは座標名へ落とす（空欄の席を作らない）
    static func lcd(_ candidates: [String?], fallback: String) -> String {
        for case let candidate? in candidates {
            let ascii = String(decoding: candidate.utf8.filter { (0x20...0x7E).contains($0) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            if !ascii.isEmpty { return String(ascii.prefix(12)) }
        }
        return fallback
    }

    // MARK: - ボタンの効き先

    private static func isStepped(_ unit: AudioUnitParameterUnit) -> Bool {
        unit == .boolean || unit == .indexed
    }

    /// 段つきパラメータの次の値（末尾の次は先頭）。連続値は nil — 軽く触れただけで音が飛ばないように
    static func nextStep(
        value: AUValue, min: AUValue, max: AUValue, unit: AudioUnitParameterUnit
    ) -> AUValue? {
        guard isStepped(unit), max > min else { return nil }
        if unit == .boolean { return value >= (min + max) / 2 ? min : max }
        let next = value.rounded() + 1
        return next > max ? min : next
    }

    /// 初期値が分からないときの戻り先 = 中央。段つきは必ず段の上に置く
    static func middle(min: AUValue, max: AUValue, unit: AudioUnitParameterUnit) -> AUValue {
        let middle = (min + max) / 2
        return isStepped(unit) ? middle.rounded(.down) : middle
    }

    /// パラメータの初期値。AUv3 には問い合わせ口が無いので、分かるものだけ答える
    static func defaultValue(of mapping: FaceKnobMapping, in strip: any KnobControllableStrip) -> AUValue? {
        let nodeID = mapping.nodeID ?? strip.defaultMacroNodeID
        guard let node = strip.stackPluginNodes.first(where: { $0.id == nodeID }) else { return nil }
        if node.auAudioUnit is LadyRed {
            return Int(exactly: mapping.address).flatMap(LadyRedParameter.init(rawValue:))?.initial
        }
        if node.auAudioUnit is BuiltinSynthAU {
            return Int(exactly: mapping.address).flatMap(SynthParameter.init(rawValue:))?.spec.initial
        }
        if node.auAudioUnit is LadyMultiSampler {
            return Int(exactly: mapping.address).flatMap(MultiZone.Knob.init(rawValue:))
                .map { AUValue(MultiZone().value($0)) }
        }
        let flags = AudioComponentFlags(rawValue: node.auAudioUnit.componentDescription.componentFlags)
        guard !flags.contains(.isV3AudioUnit), let unit = node.avAudioUnit?.audioUnit,
              let id = AudioUnitParameterID(exactly: mapping.address) else { return nil }
        var info = AudioUnitParameterInfo()
        var size = UInt32(MemoryLayout<AudioUnitParameterInfo>.size)
        guard AudioUnitGetProperty(
            unit, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global, id, &info, &size) == noErr
        else { return nil }
        if info.flags.contains(.flag_CFNameRelease) {
            info.cfNameString?.release()
            if info.unit == .customUnit { info.unitName?.release() }
        }
        return info.defaultValue
    }

    static func ladyRed(in strip: any KnobControllableStrip) -> LadyRed? {
        (strip as? InstrumentSlot)?.audioUnit?.auAudioUnit as? LadyRed
    }
}
