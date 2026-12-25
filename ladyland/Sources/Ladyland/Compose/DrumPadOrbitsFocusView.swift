//! **`◎ Drum Pad Orbits`** — Compose 下段 FocusGroup のタブ（design/21 §6、Calm Hardware Orbit）。
//!
//! 左 = 物理パッドの盤面（FGDP-50 / 4×4 / 4×2）。各パッドの中に、そのパッド固有の周期で回る円周。
//! 右 = 選択パッドの拡大リングとインスペクタ（周期・分割・Mute / Clear、サンプラーのクイック確認）。
//!
//! ⚠️ **静謐トーン（必須拘束）**:
//! - パッドの面・外枠は発音で点滅させない。寸法（scale = 1.0）も色も動かさない
//! - 未登録（空）パッドはリングを描かず、テキスト ON 時のみ内側右下隅に控えめな刻印（またはサンプル名）を置く
//! - パターン登録済みパッドだけ面積重心ど真ん中に針なしの静止オービット円（フル半径）を表示し、発音した打点ドット**自身の輝度だけ**が約 180ms で減衰点灯
//! - 右ペインの拡大リング（`bigRing`）も時計の針は描かず、再生中かつ登録済みのときだけ円周上を滑る小位相ビーズを表示
//! - 区画（ツールバー帯・左右ペイン境界）は直角 0pt。角丸はクリックできるボタン・パッドだけ

import AppKit
import CreoUI
import StoryKit
import SwiftUI

struct DrumPadOrbitsFocusView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var orbits: DrumOrbitController
    let track: Int
    @AppStorage(Fgdp50Silhouette.showLabelsStorageKey) private var showPadLabels = true
    @State private var newStepVelocity: Double = 100

    private var document: DrumOrbitDocument { orbits.document(for: track) }
    private var sampler: LadyMultiSampler? { appState.multiSampler(on: track) }
    private var padMap: FgdpPadMap { sampler?.padMap ?? .p07 }
    private var layout: DrumOrbitLayout {
        document.layout ?? DrumOrbitLayout.autoSelect(connectedSources: appState.midiConnectedSources)
    }
    private var cells: [OrbitPadCell] { layout.cells(mirrored: document.mirrored, padMap: padMap) }
    private var selectedNote: UInt8? { orbits.selectedNote(for: track) }
    private var hasInstrument: Bool { appState.storySlot(track)?.instrumentNode != nil }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(theme.surfaceBorder).frame(height: 1)
            if hasInstrument {
                HStack(spacing: 0) {
                    board
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Rectangle().fill(theme.surfaceBorder).frame(width: 1)
                    inspector
                        .frame(width: 300)
                        .frame(maxHeight: .infinity)
                }
            } else {
                loadPrompt
            }
        }
        .background(Rectangle().fill(theme.surfaceBgBase))
    }

    // MARK: - ツールバー（直角 0pt の帯）

    private var toolbar: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Button {
                orbits.togglePlay()
            } label: {
                Label(orbits.isPlaying ? "Stop" : "Play", systemImage: orbits.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(language.text("Play / stop the orbits", "オービットを再生 / 停止", "Orbits abspielen / stoppen"))

            Toggle(isOn: Binding(get: { orbits.isRecording }, set: { orbits.setRecording($0) })) {
                Label("Overdub", systemImage: "record.circle")
            }
            .toggleStyle(.button)
            .tint(theme.semanticError)
            .help(language.text("Overdub: hits on the pads are stamped without stopping (A4)",
                                "Overdub: 叩いた打点を止めずに刻む（A4）",
                                "Overdub: Schläge ohne Anhalten einprägen (A4)"))

            Toggle(isOn: Binding(get: { orbits.uiEraseHeld }, set: { orbits.setUIErase($0, track: track) })) {
                Label("Erase", systemImage: "delete.left")
            }
            .toggleStyle(.button)
            .help(language.text("Erase: hits under the playhead on the selected / struck pads are removed (A5)",
                                "Erase: 選択中・叩いたパッドの、再生位置が通過した打点を消す（A5）",
                                "Erase: Schläge an der Abspielposition auf gewählten / gespielten Pads löschen (A5)"))

            Picker("", selection: Binding(get: { document.quantize }, set: { orbits.setQuantize($0, track: track) })) {
                ForEach(FlowQuantize.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help(language.text("Input quantize (A6)", "入力クオンタイズ（A6）", "Eingabe-Quantisierung (A6)"))

            Picker("", selection: Binding(get: { layout }, set: { orbits.setLayout($0, track: track) })) {
                ForEach(DrumOrbitLayout.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()

            Toggle(isOn: Binding(get: { document.mirrored }, set: { orbits.setMirrored($0, track: track) })) {
                Text(document.mirrored ? "Left" : "Right")
            }
            .toggleStyle(.button)
            .help(language.text("Right / left-handed mirror (A1–A8 stay)", "利き手の左右反転（A1–A8 は固定）",
                                "Rechts- / Linkshänder spiegeln (A1–A8 bleiben)"))

            Toggle(isOn: $showPadLabels) {
                Label(language.text("Text", "テキスト", "Text"), systemImage: "textformat")
            }
            .toggleStyle(.button)
            .help(language.text("Show / hide pad surface text without shifting layout",
                                "盤面上のテキストを表示 / 非表示（要素の位置は変わりません）",
                                "Pad-Text ein- / ausblenden ohne Layout-Verschiebung"))

            Spacer(minLength: 0)

            if let sampler {
                let mode = sampler.flowState.mode
                Text(mode == .flow ? "FLOW" : "PLAY")
                    .font(LadylandFont.chipBold)
                    .foregroundColor(mode == .flow ? theme.brandPrimary : theme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .strokeBorder(theme.surfaceBorder, lineWidth: 1))
                Button {
                    appState.openSamplerTab(forDrumTrack: track)
                } label: {
                    Label(language.text("Sampler", "サンプラー", "Sampler"), systemImage: "slider.horizontal.3")
                }
                .help(language.text("Pin the Finger Sampler 50 tab next to this one",
                                    "隣に Finger Sampler 50 タブをピン留め",
                                    "Finger Sampler 50-Tab daneben anheften"))
            }

            Button {
                appState.syncDrumOrbitsToStory(track: track)
            } label: {
                Label(language.text("Sync to Story", "Story へ同期", "Mit Story synchronisieren"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .help(language.text("Write the orbits into the drum pattern of story.kdl",
                                "オービットを story.kdl の Drum パターンへ書き出す",
                                "Orbits in das Drum-Pattern von story.kdl schreiben"))

            Button(role: .destructive) {
                orbits.clearAll(track: track)
            } label: {
                Label(language.text("Clear All", "全消去", "Alles löschen"), systemImage: "trash")
            }
            .disabled(!document.hasHits)
        }
        .font(LadylandFont.chip)
        .controlSize(.small)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, CreoUITokens.spacingS)
        .padding(.vertical, 6)
        .background(Rectangle().fill(theme.surfaceSurface))
    }

    // MARK: - 空の席

    private var loadPrompt: some View {
        VStack(spacing: CreoUITokens.spacingS) {
            Image(systemName: "circle.circle")
                .font(.system(size: 22))
                .foregroundColor(theme.textTertiary)
            Text(language.text("No instrument on this drum track yet.", "この Drum トラックにはまだ音源がありません。",
                               "Auf dieser Drum-Spur ist noch kein Instrument."))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textSecondary)
            Button {
                Task { await appState.loadMultiSamplerStarterKit(track: track) }
            } label: {
                Label(language.text("Load Finger Sampler 50 + Starter Kit", "Finger Sampler 50 + Starter Kit を読み込む",
                                    "Finger Sampler 50 + Starter Kit laden"), systemImage: "square.and.arrow.down")
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 左: 物理シルエット盤面

    private var board: some View {
        GeometryReader { proxy in
            let area = boardRect(in: proxy.size)
            let cells = cells
            let snapshot = sampler?.snapshot()
            let flowMode = snapshot?.mode == .flow
            let padNames: [FgdpPadID: String] = snapshot.map {
                Dictionary(uniqueKeysWithValues: $0.pads.compactMap { info in
                    info.sourceName.map { (info.pad, $0) }
                })
            } ?? [:]
            let layoutEntries = cells.map { cell in
                let rect = padRect(cell, in: area)
                return (
                    cell: cell,
                    rect: rect,
                    path: padPath(cell, rect: rect, area: area),
                    localPath: localPadPath(cell, rect: rect, area: area),
                    geometry: padGeometry(cell, rect: rect, area: area)
                )
            }
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !orbits.isPlaying)) { _ in
                    let uptime = ProcessInfo.processInfo.systemUptime
                    let beat = orbits.displayBeat(at: uptime)
                    Canvas { canvas, _ in
                        for entry in layoutEntries {
                            drawPad(entry.cell, path: entry.path, geometry: entry.geometry,
                                    in: &canvas, beat: beat, uptime: uptime, flowMode: flowMode)
                        }
                    }
                }
                ForEach(layoutEntries, id: \.cell.id) { entry in
                    Color.clear
                        .contentShape(entry.localPath)
                        .frame(width: entry.rect.width, height: entry.rect.height)
                        .help(entry.cell.label)
                        .position(x: entry.rect.midX, y: entry.rect.midY)
                        .onTapGesture { tap(entry.cell) }
                    padLabelView(entry.cell, rect: entry.rect, localPath: entry.localPath,
                                 geometry: entry.geometry, flowMode: flowMode, padNames: padNames)
                }
            }
        }
        .padding(CreoUITokens.spacingS)
    }

    private func tap(_ cell: OrbitPadCell) {
        orbits.select(track: track, note: cell.note)
        if let pad = cell.fgdpPad { sampler?.focus(pad) }
        if orbits.uiEraseHeld { orbits.setUIErase(true, track: track) }
        if NSEvent.modifierFlags.contains(.option) { orbits.audition(track: track, note: cell.note) }
    }

    private func boardRect(in size: CGSize) -> CGRect {
        let aspect = layout.aspectRatio
        var width = size.width
        var height = width / aspect
        if height > size.height {
            height = size.height
            width = height * aspect
        }
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    private func padRect(_ cell: OrbitPadCell, in area: CGRect) -> CGRect {
        if let pad = cell.fgdpPad {
            return Fgdp50Silhouette.bounds(for: pad, in: area, mirrored: document.mirrored)
        }
        let width = cell.size.width * area.width
        let height = cell.size.height * area.height
        return CGRect(x: area.minX + cell.center.x * area.width - width / 2,
                      y: area.minY + cell.center.y * area.height - height / 2,
                      width: width, height: height)
    }

    private func padPath(_ cell: OrbitPadCell, rect: CGRect, area: CGRect) -> Path {
        if let pad = cell.fgdpPad {
            return Fgdp50Silhouette.path(for: pad, in: area, mirrored: document.mirrored)
        }
        return Path(roundedRect: rect, cornerRadius: min(CreoUITokens.radiusM, rect.height * 0.18))
    }

    private func localPadPath(_ cell: OrbitPadCell, rect: CGRect, area: CGRect) -> Path {
        if let pad = cell.fgdpPad {
            let shifted = CGRect(x: area.minX - rect.minX, y: area.minY - rect.minY,
                                 width: area.width, height: area.height)
            return Fgdp50Silhouette.path(for: pad, in: shifted, mirrored: document.mirrored)
        }
        let localRect = CGRect(origin: .zero, size: rect.size)
        return Path(roundedRect: localRect, cornerRadius: min(CreoUITokens.radiusM, localRect.height * 0.18))
    }

    private func padGeometry(_ cell: OrbitPadCell, rect: CGRect, area: CGRect) -> Fgdp50Silhouette.PadOrbitGeometry {
        let center: CGPoint
        let baseRadius: CGFloat
        let bottomRight: CGPoint
        let bottomRightMaxWidth: CGFloat
        let padHeight: CGFloat
        if let pad = cell.fgdpPad {
            center = Fgdp50Silhouette.center(for: pad, in: area, mirrored: document.mirrored)
            baseRadius = Fgdp50Silhouette.inradius(for: pad, in: area) * 0.58
            bottomRight = Fgdp50Silhouette.bottomRightAnchor(for: pad, in: area, mirrored: document.mirrored)
            bottomRightMaxWidth = Fgdp50Silhouette.bottomRightMaxWidth(for: pad, in: area, mirrored: document.mirrored)
            let span = Fgdp50Silhouette.verticalSpan(for: pad, in: area)
            padHeight = max(1, span.bottom - span.top)
        } else {
            center = CGPoint(x: rect.midX, y: rect.midY)
            baseRadius = min(rect.width, rect.height) * 0.34
            let inset = max(3, min(6, rect.height * 0.08))
            bottomRight = CGPoint(x: rect.maxX - inset, y: rect.maxY - inset)
            bottomRightMaxWidth = max(12, rect.width - inset * 2)
            padHeight = rect.height
        }
        return Fgdp50Silhouette.orbitGeometry(
            center: center, bottomRight: bottomRight,
            bottomRightMaxWidth: bottomRightMaxWidth,
            padHeight: padHeight, baseRadius: baseRadius
        )
    }

    private func drawPad(_ cell: OrbitPadCell, path: Path, geometry: Fgdp50Silhouette.PadOrbitGeometry,
                         in canvas: inout GraphicsContext, beat: Double, uptime: TimeInterval, flowMode: Bool) {
        let orbit = document.orbit(for: cell.note)
        let selected = selectedNote == cell.note
        let armed = orbits.isEraseActive && orbits.eraseArmed[track]?.contains(cell.note) == true
        // 面と外枠は静止（発音で変えない）。選択だけ外枠の色で示す
        canvas.fill(path, with: .color(theme.surfaceSurface))
        canvas.stroke(path, with: .color(selected ? theme.brandPrimary : theme.surfaceBorder),
                      style: StrokeStyle(lineWidth: selected ? 1.5 : 1))
        if armed {
            canvas.stroke(path, with: .color(theme.semanticError),
                          style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        let isFlowControl = flowMode && cell.fgdpPad?.isTopRow == true
        // テキスト OFF 基準の重心ど真ん中オービット円（0.0pt シフト不変）
        if !orbit.isIdle && !isFlowControl {
            drawOrbit(orbit, note: cell.note, in: &canvas, center: geometry.orbitCenter,
                      radius: geometry.orbitRadius, beat: beat, uptime: uptime,
                      dotRadius: max(1.5, geometry.orbitRadius * 0.14), steps: false,
                      showPhaseBead: false)
        }
    }

    /// 静的単一右下ラベルスロット（60fps `TimelineView` の外でネイティブ省略描画、0.0pt シフト不変）
    private func padLabelView(_ cell: OrbitPadCell, rect: CGRect, localPath: Path,
                              geometry: Fgdp50Silhouette.PadOrbitGeometry,
                              flowMode: Bool, padNames: [FgdpPadID: String]) -> some View {
        let resolvedPad = cell.fgdpPad ?? padMap.pad(forNote: cell.note)
        let resolved = Fgdp50Silhouette.resolvePadLabel(
            pad: cell.fgdpPad, fallbackLabel: cell.label,
            flowMode: flowMode, sourceName: resolvedPad.flatMap { padNames[$0] }
        )
        let color: Color = switch resolved.kind {
        case .flowRole: theme.textSecondary.opacity(0.85)
        case .sample: theme.textPrimary.opacity(0.85)
        case .padID: theme.textTertiary.opacity(0.45)
        }
        let localBottomRight = CGPoint(
            x: geometry.labelBottomRight.x - rect.minX,
            y: geometry.labelBottomRight.y - rect.minY
        )
        return ZStack(alignment: .topLeading) {
            Color.clear
            Text(resolved.text)
                .font(.system(size: geometry.labelFontSize, weight: resolved.kind == .padID ? .semibold : .medium))
                .foregroundColor(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: geometry.labelMaxWidth, alignment: .trailing)
                .offset(
                    x: localBottomRight.x - geometry.labelMaxWidth,
                    y: localBottomRight.y - geometry.labelFontSize - 2
                )
        }
        .frame(width: rect.width, height: rect.height)
        .clipShape(localPath)
        .opacity(showPadLabels ? 1 : 0)
        .allowsHitTesting(false)
        .position(x: rect.midX, y: rect.midY)
    }

    /// 円周: 細い静止リング + 12時小目盛 + 打点ドット（時計の針は描かない。右拡大リングのみ控えめな位相ビーズ）
    private func drawOrbit(_ orbit: PadOrbit, note: UInt8, in canvas: inout GraphicsContext, center: CGPoint,
                           radius: CGFloat, beat: Double, uptime: TimeInterval, dotRadius: CGFloat,
                           steps: Bool, showPhaseBead: Bool) {
        let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        canvas.stroke(ring, with: .color(theme.textTertiary.opacity(0.45)), lineWidth: 0.75)
        if steps {
            for step in 0..<orbit.steps {
                let point = Self.point(center: center, radius: radius, phase: Double(step) / Double(orbit.steps))
                let tick = step % 4 == 0 ? dotRadius * 0.5 : dotRadius * 0.3
                canvas.fill(Path(ellipseIn: CGRect(x: point.x - tick, y: point.y - tick, width: tick * 2, height: tick * 2)),
                            with: .color(theme.textTertiary.opacity(0.6)))
            }
        }
        // 12 時マーカー
        let top = Self.point(center: center, radius: radius, phase: 0)
        var marker = Path()
        marker.move(to: CGPoint(x: top.x, y: top.y - dotRadius * 0.9))
        marker.addLine(to: CGPoint(x: top.x, y: top.y + dotRadius * 0.9))
        canvas.stroke(marker, with: .color(theme.textTertiary.opacity(0.7)), lineWidth: 0.75)

        guard !orbit.isIdle else { return }
        for hit in orbit.hits {
            let point = Self.point(center: center, radius: radius, phase: hit.phase)
            let flash = orbits.flashLevel(track: track, note: note, phase: hit.phase, at: uptime)
            let base = orbit.muted ? 0.25 : 0.35 + 0.45 * Double(hit.velocity) / 127
            let opacity = base + (1 - base) * flash
            canvas.fill(Path(ellipseIn: CGRect(x: point.x - dotRadius, y: point.y - dotRadius,
                                               width: dotRadius * 2, height: dotRadius * 2)),
                        with: .color(theme.brandPrimary.opacity(opacity)))
        }
        if showPhaseBead, orbits.isPlaying {
            let bead = Self.point(center: center, radius: radius, phase: orbit.phase(atBeat: beat))
            let beadRadius: CGFloat = 2.75
            canvas.fill(Path(ellipseIn: CGRect(x: bead.x - beadRadius, y: bead.y - beadRadius,
                                               width: beadRadius * 2, height: beadRadius * 2)),
                        with: .color(theme.textSecondary.opacity(orbit.muted ? 0.3 : 0.7)))
        }
    }

    /// 位相 → 円周上の点（12 時起点・時計回り）
    static func point(center: CGPoint, radius: CGFloat, phase: Double) -> CGPoint {
        let angle = DrumOrbitMath.normalized(phase) * 2 * .pi
        return CGPoint(x: center.x + radius * CGFloat(sin(angle)), y: center.y - radius * CGFloat(cos(angle)))
    }

    // MARK: - 右: 拡大リング & インスペクタ

    private var inspector: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            if let note = selectedNote {
                let orbit = document.orbit(for: note)
                let cell = cells.first { $0.note == note }
                HStack {
                    Text(cell?.label ?? "Note \(note)")
                        .font(LadylandFont.chipHeading)
                    Text("#\(note)")
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textTertiary)
                    Spacer()
                    Button {
                        orbits.audition(track: track, note: note)
                    } label: {
                        Image(systemName: "speaker.wave.2")
                    }
                    .help(language.text("Audition", "試聴", "Vorhören"))
                }
                bigRing(orbit, note: note)
                    .frame(height: 200)
                cyclePills(orbit, note: note)
                HStack {
                    Stepper(value: Binding(get: { orbit.steps }, set: { orbits.setSteps($0, track: track, note: note) }),
                            in: PadOrbit.stepRange) {
                        Text(language.text("Steps \(orbit.steps)", "分割 \(orbit.steps)", "Schritte \(orbit.steps)"))
                    }
                }
                HStack {
                    Text(language.text("Velocity", "ベロシティ", "Anschlag"))
                    Slider(value: $newStepVelocity, in: 1...127)
                    Text("\(Int(newStepVelocity))").monospacedDigit()
                }
                HStack {
                    Toggle(isOn: Binding(get: { orbit.muted }, set: { orbits.setMuted($0, track: track, note: note) })) {
                        Text("Mute")
                    }
                    .toggleStyle(.button)
                    Button(language.text("Clear", "消去", "Löschen")) { orbits.clearPad(track: track, note: note) }
                        .disabled(orbit.hits.isEmpty)
                }
                if let sampler, let pad = cell?.fgdpPad ?? padMap.pad(forNote: note) {
                    samplerInfo(sampler, pad: pad)
                }
                Spacer(minLength: 0)
            } else {
                Spacer()
                Text(language.text("Click a pad (or hit one) to edit its orbit.",
                                   "パッドをクリック（または叩く）とオービットを編集できます。",
                                   "Klicke (oder spiele) ein Pad, um seinen Orbit zu bearbeiten."))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .font(LadylandFont.chip)
        .controlSize(.small)
        .padding(CreoUITokens.spacingS)
        .background(Rectangle().fill(theme.surfaceSurface))
    }

    private func bigRing(_ orbit: PadOrbit, note: UInt8) -> some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            let radius = side * 0.4
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !orbits.isPlaying)) { _ in
                    let uptime = ProcessInfo.processInfo.systemUptime
                    let beat = orbits.displayBeat(at: uptime)
                    Canvas { canvas, _ in
                        drawOrbit(orbit, note: note, in: &canvas, center: center, radius: radius,
                                  beat: beat, uptime: uptime, dotRadius: 5, steps: true,
                                  showPhaseBead: true)
                    }
                }
                // ステップドット: クリックで打点 ON / OFF。右クリックでベロシティ
                ForEach(0..<orbit.steps, id: \.self) { step in
                    let point = Self.point(center: center, radius: radius, phase: Double(step) / Double(orbit.steps))
                    Circle()
                        .fill(Color.clear)
                        .contentShape(Circle())
                        .frame(width: 16, height: 16)
                        .position(point)
                        .onTapGesture {
                            orbits.toggleStep(step, track: track, note: note, velocity: UInt8(newStepVelocity))
                        }
                        .contextMenu {
                            if let index = orbit.hitIndex(atStep: step) {
                                ForEach([40, 70, 100, 127], id: \.self) { velocity in
                                    Button("Velocity \(velocity)") {
                                        orbits.setVelocity(UInt8(velocity), track: track, note: note, hitIndex: index)
                                    }
                                }
                            }
                        }
                }
            }
        }
    }

    private func cyclePills(_ orbit: PadOrbit, note: UInt8) -> some View {
        HStack(spacing: 3) {
            ForEach(FlowCycle.allCases, id: \.self) { cycle in
                let active = orbit.cycle == cycle
                Button {
                    orbits.setCycle(cycle, track: track, note: note)
                } label: {
                    Text(cycle.title)
                        .font(LadylandFont.chip)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .foregroundColor(active ? theme.surfaceBgBase : theme.textSecondary)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(active ? theme.brandPrimary : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .strokeBorder(active ? theme.brandPrimary : theme.surfaceBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .help(language.text("Cycle of this pad (A7)", "このパッドの周期（A7）", "Zyklus dieses Pads (A7)"))
    }

    private func samplerInfo(_ sampler: LadyMultiSampler, pad: FgdpPadID) -> some View {
        let zone = sampler.zone(for: pad)
        let name = sampler.snapshot().pads.first { $0.pad == pad }?.sourceName
        return VStack(alignment: .leading, spacing: 3) {
            Rectangle().fill(theme.surfaceBorder).frame(height: 1)
            Text("Finger Sampler 50 — \(pad.rawValue)")
                .font(LadylandFont.chipHeading)
            Text(language.text("Sample: \(name ?? "—")", "サンプル: \(name ?? "—")", "Sample: \(name ?? "—")"))
            Text("Choke Group: \(zone.map { $0.chokeGroup == 0 ? "Off" : String($0.chokeGroup) } ?? "—")")
            Text("Poly AT: \(zone?.atTarget.title ?? "—")")
            Button {
                sampler.focus(pad)
                appState.openSamplerTab(forDrumTrack: track)
            } label: {
                Label(language.text("Edit Sample / Chop", "サンプル / チョップを編集", "Sample / Chop bearbeiten"),
                      systemImage: "slider.horizontal.3")
            }
        }
        .foregroundColor(theme.textSecondary)
    }
}

// MARK: - 別ウィンドウ

/// `Drum Pad Orbits` の別ウィンドウ（FocusGroup の「別窓」）。`PaneWindowController` と同じ NSWindow 直接管理
@MainActor
final class DrumOrbitWindows {
    static let shared = DrumOrbitWindows()
    private var windows: [Int: NSWindow] = [:]

    func open(track: Int, appState: AppState) {
        if let window = windows[track], window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: ThemedRoot {
            DrumPadOrbitsFocusView(orbits: appState.drumOrbits, track: track)
                .environmentObject(appState)
        })
        let window = NSWindow(contentViewController: host)
        window.title = "Drum Pad Orbits"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 980, height: 560))
        window.contentMinSize = NSSize(width: 720, height: 420)
        window.center()
        window.makeKeyAndOrderFront(nil)
        windows[track] = window
    }
}
