//! 長尺セッション（30〜42 分）の波形スライサーを支える純粋な部品（design/21 §5.1）。
//!
//! - `SourcePeakPyramid` / `MultiSourceBuffer.waveformPeaks` — 可視区間のピーク抽出
//! - `ZoomViewport` — ズーム窓（ズーム / パン / クランプ / 再生カーソル追従）
//! - `WaveformDrag` — 波形上のドラッグが「端の微調整」か「新規選択」か
//! - `SessionTimeFormat` — `mm:ss.d`

import Accelerate
import Foundation

// MARK: - ピーク

/// 読み込み時に 1 回だけ作る min/max の段（64 / 1024 フレーム）。
///
/// 全体表示では 1 列が数十万フレームになる。生サンプルの間引きは遅い（飛び飛びのメモリ読み）うえに
/// ドラムのアタックを取りこぼすので、畳んだ段から**取りこぼしなく**集計する。
/// 大きさは元の約 2%（42 分 / 96kHz で約 30MB）
struct SourcePeakPyramid {
    struct Level {
        let block: Int
        let lows: [Float]
        let highs: [Float]
    }

    static let fineBlock = 64
    static let coarseRatio = 16
    /// 1 列に段のブロックが 4 個以上入るときだけその段を使う
    static let blocksPerColumn = 4

    let fine: Level
    let coarse: Level

    init(fine: Level, coarse: Level) {
        self.fine = fine
        self.coarse = coarse
    }

    init(left: UnsafePointer<Float>, right: UnsafePointer<Float>?, frames: Int) {
        let fineBlocks = frames > 0 ? (frames + Self.fineBlock - 1) / Self.fineBlock : 0
        var fineLows = [Float](repeating: 0, count: fineBlocks)
        var fineHighs = [Float](repeating: 0, count: fineBlocks)

        if fineBlocks > 0 {
            fineLows.withUnsafeMutableBufferPointer { lowsBuf in
                fineHighs.withUnsafeMutableBufferPointer { highsBuf in
                    let lowsBase = UInt(bitPattern: lowsBuf.baseAddress!)
                    let highsBase = UInt(bitPattern: highsBuf.baseAddress!)
                    let leftBase = UInt(bitPattern: left)
                    let rightBase = right.map { UInt(bitPattern: $0) } ?? 0
                    let block = Self.fineBlock

                    // 長尺音源（約 10 秒超）はマルチコアで分割集計する（各ワーカーは排他的な index 範囲のみ書く）
                    if fineBlocks >= 8_192 {
                        let workers = min(8, max(2, fineBlocks / 4_096))
                        let chunk = (fineBlocks + workers - 1) / workers
                        DispatchQueue.concurrentPerform(iterations: workers) { worker in
                            let firstBlock = worker * chunk
                            let lastBlock = min(fineBlocks, firstBlock + chunk)
                            guard firstBlock < lastBlock else { return }
                            let lOut = UnsafeMutablePointer<Float>(bitPattern: lowsBase)!
                            let hOut = UnsafeMutablePointer<Float>(bitPattern: highsBase)!
                            let lIn = UnsafePointer<Float>(bitPattern: leftBase)!
                            let rIn = rightBase != 0 ? UnsafePointer<Float>(bitPattern: rightBase) : nil
                            for index in firstBlock..<lastBlock {
                                let start = index * block
                                let cnt = min(block, frames - start)
                                var r = Self.range(lIn + start, lIn + start, cnt)
                                if let rIn {
                                    let other = Self.range(rIn + start, rIn + start, cnt)
                                    r = (min(r.low, other.low), max(r.high, other.high))
                                }
                                lOut[index] = r.low
                                hOut[index] = r.high
                            }
                        }
                    } else {
                        let lOut = lowsBuf.baseAddress!
                        let hOut = highsBuf.baseAddress!
                        for index in 0..<fineBlocks {
                            let start = index * block
                            let cnt = min(block, frames - start)
                            var r = Self.range(left + start, left + start, cnt)
                            if let right {
                                let other = Self.range(right + start, right + start, cnt)
                                r = (min(r.low, other.low), max(r.high, other.high))
                            }
                            lOut[index] = r.low
                            hOut[index] = r.high
                        }
                    }
                }
            }
        }

        let coarse = fineLows.withUnsafeBufferPointer { lows in
            fineHighs.withUnsafeBufferPointer { highs in
                Self.fold(count: lows.count, block: Self.coarseRatio) { start, count in
                    Self.range(lows.baseAddress! + start, highs.baseAddress! + start, count)
                }
            }
        }
        self.fine = Level(block: Self.fineBlock, lows: fineLows, highs: fineHighs)
        self.coarse = Level(block: Self.fineBlock * Self.coarseRatio, lows: coarse.lows, highs: coarse.highs)
    }

    /// 生 PCM バッファの読み込み完了前でもディスクキャッシュ済みピラミッドだけで波形ピーク列を即座に生成する
    func previewEnvelope(
        frames: Int,
        rate: Double,
        startSeconds: Double,
        endSeconds: Double,
        columns: Int
    ) -> LadySampler.PeakEnvelope {
        let first = startSeconds * rate
        let perColumn = (endSeconds - startSeconds) * rate / Double(max(1, columns))
        guard columns > 0, frames > 0, rate > 0, first.isFinite, perColumn.isFinite, perColumn > 0, !fine.lows.isEmpty else {
            return LadySampler.PeakEnvelope(lows: [], highs: [])
        }
        var lows = [Float](repeating: 0, count: columns), highs = lows
        let limit = Double(frames)
        let selectedLevel = level(framesPerColumn: perColumn)

        func frame(_ column: Int) -> Int {
            var position = first + Double(column) * perColumn
            if let selectedLevel, column > 0, column < columns {
                position = (position / Double(selectedLevel.block)).rounded() * Double(selectedLevel.block)
            }
            return Int(min(max(0, position.rounded(.down)), limit))
        }

        func rangeFromPyramid(_ start: Int, _ end: Int, level curLevel: Level?) -> (low: Float, high: Float) {
            guard start < end else { return (0, 0) }
            if let curLevel, curLevel.block > fine.block {
                let from = (start + curLevel.block - 1) / curLevel.block
                let to = end / curLevel.block
                guard from < to else { return rangeFromPyramid(start, end, level: fine) }
                let body = curLevel.lows.withUnsafeBufferPointer { lPtr in
                    curLevel.highs.withUnsafeBufferPointer { hPtr in
                        Self.range(lPtr.baseAddress! + from, hPtr.baseAddress! + from, to - from)
                    }
                }
                let head = rangeFromPyramid(start, from * curLevel.block, level: fine)
                let tail = rangeFromPyramid(to * curLevel.block, end, level: fine)
                return (min(body.low, head.low, tail.low), max(body.high, head.high, tail.high))
            }
            // fine 段（64 サンプル単位）で集計する（最終端ブロックも fine の末尾要素がそのまま保持している）
            let maxIdx = fine.lows.count - 1
            let firstFine = min(maxIdx, max(0, start / fine.block))
            let lastFine = min(maxIdx, max(firstFine, (end - 1) / fine.block))
            let count = lastFine - firstFine + 1
            return fine.lows.withUnsafeBufferPointer { lPtr in
                fine.highs.withUnsafeBufferPointer { hPtr in
                    Self.range(lPtr.baseAddress! + firstFine, hPtr.baseAddress! + firstFine, count)
                }
            }
        }

        for column in 0..<columns {
            let position = first + Double(column) * perColumn
            guard position < limit, position + perColumn > 0 else { continue }
            let start = frame(column)
            let end = min(frames, max(start + 1, frame(column + 1)))
            guard start < end else { continue }
            let r = rangeFromPyramid(start, end, level: selectedLevel)
            lows[column] = min(0, r.low)
            highs[column] = max(0, r.high)
        }
        return LadySampler.PeakEnvelope(lows: lows, highs: highs)
    }

    /// この密度（1 列あたりのフレーム数）で読む段。nil = 生サンプルを全部読む
    func level(framesPerColumn: Double) -> Level? {
        if framesPerColumn >= Double(coarse.block * Self.blocksPerColumn) { return coarse }
        if framesPerColumn >= Double(fine.block * Self.blocksPerColumn) { return fine }
        return nil
    }

    /// 素材全体の厳密な最大絶対振幅（`vDSP` で coarse 段を集計するため 30 分超音源でも < 0.05ms）
    var maxAbsPeak: Float {
        if !coarse.lows.isEmpty {
            let r = coarse.lows.withUnsafeBufferPointer { lPtr in
                coarse.highs.withUnsafeBufferPointer { hPtr in
                    Self.range(lPtr.baseAddress!, hPtr.baseAddress!, coarse.lows.count)
                }
            }
            return max(abs(r.low), abs(r.high))
        }
        if !fine.lows.isEmpty {
            let r = fine.lows.withUnsafeBufferPointer { lPtr in
                fine.highs.withUnsafeBufferPointer { hPtr in
                    Self.range(lPtr.baseAddress!, hPtr.baseAddress!, fine.lows.count)
                }
            }
            return max(abs(r.low), abs(r.high))
        }
        return 0
    }

    static func range(_ lows: UnsafePointer<Float>, _ highs: UnsafePointer<Float>, _ count: Int) -> (low: Float, high: Float) {
        var low: Float = 0, high: Float = 0
        vDSP_minv(lows, 1, &low, vDSP_Length(count))
        vDSP_maxv(highs, 1, &high, vDSP_Length(count))
        return (low, high)
    }

    private static func fold(count: Int, block: Int,
                             _ body: (Int, Int) -> (low: Float, high: Float)) -> (lows: [Float], highs: [Float]) {
        let blocks = (count + block - 1) / block
        var lows = [Float](repeating: 0, count: blocks), highs = lows
        for index in 0..<blocks {
            let start = index * block
            (lows[index], highs[index]) = body(start, min(block, count - start))
        }
        return (lows, highs)
    }
}

extension MultiSourceBuffer {
    /// `[startSeconds, endSeconds)` を `columns` 列に割った L/R 合成の最小・最大（0 を必ず含む = 塗りの波形）。
    /// 素材の外は 0。区間や列数が不正なら空。
    /// ⚠️ `commit` 後のバッファは不変なので**ロックの外で呼ぶ**
    func waveformPeaks(startSeconds: Double, endSeconds: Double, columns: Int) -> LadySampler.PeakEnvelope {
        let first = startSeconds * rate
        let perColumn = (endSeconds - startSeconds) * rate / Double(max(1, columns))
        guard columns > 0, frames > 0, first.isFinite, perColumn.isFinite, perColumn > 0 else {
            return LadySampler.PeakEnvelope(lows: [], highs: [])
        }
        var lows = [Float](repeating: 0, count: columns), highs = lows
        let limit = Double(frames)
        let level = peakPyramid?.level(framesPerColumn: perColumn)
        // 列の境目。Int へ直す前に素材の範囲へ丸める（桁外れの秒数でも落ちない）。
        // 段を使うとき、内側の境目はブロックに揃える（ずれは 1/8 列以下・各サンプルはちょうど 1 列に入る）。
        // 可視区間の両端だけは揃えず、端数を生サンプルまで降りて読む — 全列でやると飛び飛びの読みで 0.3ms を超える
        func frame(_ column: Int) -> Int {
            var position = first + Double(column) * perColumn
            if let level, column > 0, column < columns {
                position = (position / Double(level.block)).rounded() * Double(level.block)
            }
            return Int(min(max(0, position.rounded(.down)), limit))
        }
        for column in 0..<columns {
            let position = first + Double(column) * perColumn
            guard position < limit, position + perColumn > 0 else { continue }
            let start = frame(column)
            let end = min(frames, max(start + 1, frame(column + 1)))
            guard start < end else { continue }
            let range = peakRange(start, end, level: level)
            lows[column] = min(0, range.low)
            highs[column] = max(0, range.high)
        }
        return LadySampler.PeakEnvelope(lows: lows, highs: highs)
    }

    /// `[start, end)` の厳密な最小・最大。段から読むのは区間に完全に収まるブロックだけで、
    /// 両端の端数は 1 つ細かい段（最後は生サンプル）で読む — 区間外のピークを混ぜない
    private func peakRange(_ start: Int, _ end: Int, level: SourcePeakPyramid.Level?) -> (low: Float, high: Float) {
        guard start < end else { return (0, 0) }
        if let level, let pyramid = peakPyramid {
            let from = (start + level.block - 1) / level.block, to = end / level.block
            let finer = level.block == pyramid.fine.block ? nil : pyramid.fine
            guard from < to else { return peakRange(start, end, level: finer) }
            let body = level.lows.withUnsafeBufferPointer { lows in
                level.highs.withUnsafeBufferPointer { highs in
                    SourcePeakPyramid.range(lows.baseAddress! + from, highs.baseAddress! + from, to - from)
                }
            }
            let head = peakRange(start, from * level.block, level: finer)
            let tail = peakRange(to * level.block, end, level: finer)
            return (min(body.low, head.low, tail.low), max(body.high, head.high, tail.high))
        }
        var range = SourcePeakPyramid.range(left + start, left + start, end - start)
        if let right {
            let other = SourcePeakPyramid.range(right + start, right + start, end - start)
            range = (min(range.low, other.low), max(range.high, other.high))
        }
        return range
    }
}

// MARK: - ズーム窓

/// 波形の可視窓（秒）。常に `0...duration` の内側にあり、幅は `minimumSpan` 以上（素材がそれより短ければ全体）
struct ZoomViewport: Equatable {
    static let minimumSpan = 0.25

    let duration: Double
    let start: Double
    let end: Double

    /// 全体表示（Fit）
    init(duration: Double) {
        self.init(start: 0, span: duration, duration: duration)
    }

    init(start: Double, span: Double, duration: Double) {
        let duration = duration.isFinite ? max(0, duration) : 0
        let wanted = span.isFinite ? span : duration
        let span = min(max(wanted, Self.minimumSpan), duration)
        self.duration = duration
        self.start = min(max(0, start.isFinite ? start : 0), duration - span)
        self.end = self.start + span
    }

    var span: Double { end - start }
    var isFit: Bool { span >= duration - 1e-9 }
    var canZoomIn: Bool { span > min(Self.minimumSpan, duration) + 1e-9 }

    func contains(_ seconds: Double) -> Bool { seconds >= start && seconds <= end }

    /// `factor` 倍に拡大（1 未満で縮小）。`anchor` は画面上の同じ位置に留まる（既定は窓の中心）
    func zoomed(by factor: Double, around anchor: Double? = nil) -> ZoomViewport {
        guard factor.isFinite, factor > 0, span > 0 else { return self }
        let anchor = min(max(start, anchor ?? (start + end) / 2), end)
        let target = min(max(span / factor, Self.minimumSpan), duration)
        return ZoomViewport(start: anchor - (anchor - start) / span * target, span: target, duration: duration)
    }

    func panned(by seconds: Double) -> ZoomViewport {
        ZoomViewport(start: start + seconds, span: span, duration: duration)
    }

    func centered(at seconds: Double) -> ZoomViewport {
        ZoomViewport(start: seconds - span / 2, span: span, duration: duration)
    }

    /// 選択範囲の前後に 10% ずつ余白をつけて表示（Zoom Sel）
    func zoomed(toStart from: Double, end to: Double) -> ZoomViewport {
        let span = max((to - from) * 1.2, Self.minimumSpan)
        return ZoomViewport(start: (from + to) / 2 - span / 2, span: span, duration: duration)
    }

    /// 再生カーソルが窓の外なら、それを含む窓。右へ抜けた直後は次のページ、遠くなら左 10% の位置に置く
    func following(_ cursor: Double) -> ZoomViewport {
        guard !contains(cursor) else { return self }
        let next = panned(by: span)
        if cursor > end, next.contains(cursor) { return next }
        return ZoomViewport(start: cursor - span * 0.1, span: span, duration: duration)
    }

    func x(_ seconds: Double, width: Double) -> Double {
        span > 0 ? (seconds - start) / span * width : 0
    }

    /// 画面の位置 → 秒（窓の外へはみ出したドラッグは端に留める）
    func seconds(atX x: Double, width: Double) -> Double {
        width > 0 ? start + min(max(0, x / width), 1) * span : start
    }
}

// MARK: - ドラッグ

/// メイン波形のドラッグの種類（掴んだ瞬間に決まり、離すまで変わらない）
enum WaveformDrag: Equatable {
    /// 選択の左端だけを動かす。`grab` = 掴んだ位置と端のずれ（pt）— 掴んだ瞬間に端が跳ばない
    case start(fixedEnd: Double, grab: Double)
    case end(fixedStart: Double, grab: Double)
    case create(anchor: Double)

    /// これ未満の移動はクリック（シーク）
    static let clickDistance = 3.0
    static let handleTolerance = 7.0
    /// 端どうしがぶつかったときに残す長さ（秒）
    static let minimumLength = 0.005

    static func begin(x: Double, width: Double, viewport: ZoomViewport,
                      selection: (start: Double, end: Double)?) -> WaveformDrag {
        if let selection {
            let x0 = viewport.x(selection.start, width: width), x1 = viewport.x(selection.end, width: width)
            let d0 = abs(x - x0), d1 = abs(x - x1)
            if min(d0, d1) <= handleTolerance {
                // 細い選択では両端が射程に入る — 近い方、同じなら外側の端
                let grabsStart = d0 == d1 ? x < (x0 + x1) / 2 : d0 < d1
                return grabsStart
                    ? .start(fixedEnd: selection.end, grab: x - x0)
                    : .end(fixedStart: selection.start, grab: x - x1)
            }
        }
        return .create(anchor: viewport.seconds(atX: x, width: width))
    }

    /// いまの位置での選択範囲（`snap` = Mark Snap の補正）。長さが無ければ nil
    func selection(x: Double, width: Double, viewport: ZoomViewport,
                   snap: (Double) -> Double) -> (start: Double, end: Double)? {
        switch self {
        case let .start(fixedEnd, grab):
            let moved = snap(viewport.seconds(atX: x - grab, width: width))
            return (max(0, min(moved, fixedEnd - Self.minimumLength)), fixedEnd)
        case let .end(fixedStart, grab):
            let moved = snap(viewport.seconds(atX: x - grab, width: width))
            return (fixedStart, max(moved, fixedStart + Self.minimumLength))
        case let .create(anchor):
            let a = snap(anchor), b = snap(viewport.seconds(atX: x, width: width))
            return a == b ? nil : (min(a, b), max(a, b))
        }
    }
}

// MARK: - 時刻

enum SessionTimeFormat {
    /// `14:22.3`（分は 60 を超えても繰り上げない）
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00.0" }
        let tenths = Int((seconds * 10 + 1e-6).rounded(.down))
        return String(format: "%02d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }
}
