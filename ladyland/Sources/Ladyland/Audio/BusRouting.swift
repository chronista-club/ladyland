//! Bus ルーティング（DAG 循環防止）と Solo 解決の純粋計算層（design/17）。

import Foundation

/// ストリップ（Track / Drum / Bus）の音声出力先
enum AudioOutputTarget: Codable, Equatable, Hashable {
    case master
    case bus(Int)

    var persistedString: String {
        switch self {
        case .master: return "master"
        case .bus(let index): return "bus:\(index)"
        }
    }

    init?(persistedString: String?) {
        guard let raw = persistedString else { return nil }
        if raw == "master" {
            self = .master
            return
        }
        if raw.hasPrefix("bus:"), let idx = Int(raw.dropFirst(4)), idx >= 0 {
            self = .bus(idx)
            return
        }
        return nil
    }
}

/// Mixer / X-Touch の左右 8ch レイヤー（1-tap 切替）
enum MixerLayerMode: String, Codable, Equatable, CaseIterable {
    case tracks
    case buses
}

/// Inspector・FocusPane・マクロノブ（ROTO / Keystage INST）が現在フォーカスしている編集対象ストリップ。
/// 鍵盤演奏先（`InstrumentRack.selected` = Track 0..<64）とは独立しており、Bus 編集中も鍵盤は選択 Track を鳴らし続ける。
enum MixStripTarget: Equatable, Hashable {
    case track(Int)
    case bus(Int)
}

/// Bus 間有向グラフの閉路検査（Output + Send > 0 の合算グラフ）
enum BusRoutingGraph {
    /// `source` Bus から `target` Bus への接続（Output または有効 Send）を追加しても
    /// 有向閉路が生じないかを判定する純関数。
    static func canRoute(
        fromBus source: Int,
        toBus target: Int,
        outputs: [AudioOutputTarget],
        sends: [[Int: Float]]
    ) -> Bool {
        let count = outputs.count
        guard (0..<count).contains(source),
              (0..<count).contains(target),
              source != target
        else { return false }

        // target から既存エッジを辿って source に到達できるなら、source -> target で閉路になる
        var visited = Set<Int>()
        var stack = [target]
        while let current = stack.popLast() {
            if current == source { return false }
            guard visited.insert(current).inserted else { continue }
            if current < outputs.count, case .bus(let next) = outputs[current],
               (0..<count).contains(next) {
                stack.append(next)
            }
            if current < sends.count {
                for (busIndex, level) in sends[current] where level > 0 && (0..<count).contains(busIndex) {
                    stack.append(busIndex)
                }
            }
        }
        return true
    }

    /// Bus `index` から直接出る有効な下流 Bus 集合
    static func downstreamBuses(
        output: AudioOutputTarget,
        activeSends: Set<Int>,
        busCount: Int
    ) -> Set<Int> {
        var result = Set<Int>()
        if case .bus(let target) = output, (0..<busCount).contains(target) {
            result.insert(target)
        }
        for target in activeSends where (0..<busCount).contains(target) {
            result.insert(target)
        }
        return result
    }
}

/// Track と Bus を跨ぐ Solo 抑制の純粋解決。
/// - Track が Solo のとき: その Track から Output / Send で到達する下流 Bus チェーンも開いたままにする。
/// - Bus が Solo のとき: その Bus へ音を供給する上流 Track / Bus と、その Bus から Master へ至る下流 Bus を開いたままにする。
enum SoloResolution {
    struct Strip: Equatable {
        var solo: Bool
        var output: AudioOutputTarget
        var activeSends: Set<Int>
    }

    struct Result: Equatable {
        var trackSuppressed: [Bool]
        var busSuppressed: [Bool]
    }

    static func resolve(tracks: [Strip], buses: [Strip]) -> Result {
        let anyTrackSolo = tracks.contains { $0.solo }
        let anyBusSolo = buses.contains { $0.solo }
        guard anyTrackSolo || anyBusSolo else {
            return Result(
                trackSuppressed: Array(repeating: false, count: tracks.count),
                busSuppressed: Array(repeating: false, count: buses.count))
        }

        let busCount = buses.count

        // 各 Bus から到達可能な全下流 Bus（自身を含む）を前計算
        func reachableBuses(from seeds: Set<Int>) -> Set<Int> {
            var visited = Set<Int>()
            var queue = Array(seeds)
            while let b = queue.popLast() {
                guard (0..<busCount).contains(b), visited.insert(b).inserted else { continue }
                let nexts = BusRoutingGraph.downstreamBuses(
                    output: buses[b].output,
                    activeSends: buses[b].activeSends,
                    busCount: busCount)
                queue.append(contentsOf: nexts)
            }
            return visited
        }

        // 逆に、targetBuses のいずれかへ到達できる上流 Bus を求める
        let soloedBusIndices = Set(buses.indices.filter { buses[$0].solo })
        var upstreamFeedingSoloedBus = Set<Int>()
        if !soloedBusIndices.isEmpty {
            for candidate in 0..<busCount {
                if !reachableBuses(from: [candidate]).isDisjoint(with: soloedBusIndices) {
                    upstreamFeedingSoloedBus.insert(candidate)
                }
            }
        }

        // 開く Track: 自身が Solo、または Solo 中の Bus（その上流 Bus 含む）へ Output / Send している
        var openTracks = Set<Int>()
        for (i, track) in tracks.enumerated() {
            if track.solo {
                openTracks.insert(i)
                continue
            }
            if !upstreamFeedingSoloedBus.isEmpty {
                let directTargets = BusRoutingGraph.downstreamBuses(
                    output: track.output, activeSends: track.activeSends, busCount: busCount)
                if !directTargets.isDisjoint(with: upstreamFeedingSoloedBus) {
                    openTracks.insert(i)
                }
            }
        }

        // 開く Bus:
        // 1) Solo 中の Bus 自身 + その下流 Bus + そこへ供給する上流 Bus
        // 2) 開いている Track から到達する下流 Bus
        var seedOpenBuses = upstreamFeedingSoloedBus.union(reachableBuses(from: soloedBusIndices))
        for i in openTracks {
            let directTargets = BusRoutingGraph.downstreamBuses(
                output: tracks[i].output, activeSends: tracks[i].activeSends, busCount: busCount)
            seedOpenBuses.formUnion(reachableBuses(from: directTargets))
        }

        return Result(
            trackSuppressed: tracks.indices.map { !openTracks.contains($0) },
            busSuppressed: buses.indices.map { !seedOpenBuses.contains($0) })
    }
}
