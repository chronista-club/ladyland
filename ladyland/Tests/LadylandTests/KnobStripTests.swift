//! ノブストリップ（ノブ HUD）のテスト。
//!
//! ページは受信 CC から直読み — ページ = CC ÷ 8 が正典（`KeystageKnobs`）。
//! Page +/- 自体は MIDI 無音（Keystage_MIDIimp.txt 精査 2026-08-01）なので、
//! 追従は最初のノブ 1 動きから。帯の外を材料にしない規則と、
//! ページ → 8 セルの導出をピン留めする。

import Testing

@testable import Ladyland

@Suite("ノブページ推定")
struct KnobPageInferenceTests {
    /// ⭐ **ノブ帯（CC0-63）は CC 番号がページを自己申告している**
    /// （mako 裁定 2026-08-07）。実機はデバイス自身のページ（PAGE -/+）が
    /// 送る組を決めるので、**推定ではなくそのまま読める**
    /// （`KnobSelect` は KONTROL EDITOR の表示切替にすぎず、設定不要）
    @Test("ノブ帯のページは CC から直接引ける")
    func pageFromKnobBand() {
        for (index, cells) in KnobPages.pages.enumerated() {
            for cc in cells {
                #expect(
                    FaceKnobAssignment.inferredPage(cc: cc) == index,
                    "CC\(cc) は P\(index + 1)")
            }
        }
    }

    /// ⚠️ **帯の外は材料外**（mako 裁定 2026-08-09「Page は 8 つで」）。
    /// かつては「席プールの並びの位置から引く」第 2 の答えがあり、帯と
    /// 食い違うページを返しうる出口になっていた（監査 B-1。2026-08-09 削除）
    @Test("帯の外はページを名乗らない — 第 2 の答えは消えた")
    func pageOutsideBand() {
        for cc in [64, 65, 100, 119, 127] {
            #expect(FaceKnobAssignment.inferredPage(cc: cc) == nil, "CC\(cc) は帯の外")
        }
        #expect(FaceKnobAssignment.inferredPage(cc: 0) == 0, "帯の先頭は P1")
        #expect(FaceKnobAssignment.inferredPage(cc: 63) == 7, "帯の末尾は P8")
    }

    @Test("ノブ以外が送る同番号 CC は除外 — Mod/Exp/予約/PB で誤追従しない")
    func excludesNonKnobSources() {
        #expect(
            FaceKnobAssignment.inferredPage(cc: FaceKnobAssignment.modWheelCC) == nil,
            "Mod ホイール（実機で焼いた値。CC1 ではない）")
        #expect(FaceKnobAssignment.inferredPage(cc: FaceKnobAssignment.expressionCC) == nil, "Exp ペダル")
        // ⚠️ **CC62/63 は 2026-08-07 に解放**（ページ送りが 104/105 へ移った）。
        // いまは Keystage のノブ帯 P8 の席なので、ページが引けるのが正しい
        #expect(FaceKnobAssignment.inferredPage(cc: 62) == KnobPages.page(forCC: 62))
        #expect(FaceKnobAssignment.inferredPage(cc: 63) == KnobPages.page(forCC: 63))
        #expect(FaceKnobAssignment.inferredPage(cc: 64) == nil, "サスティンペダル")
        #expect(
            FaceKnobAssignment.inferredPage(cc: FaceKnobAssignment.pitchBendControl) == nil,
            "PB 擬似 Ctrl")
        #expect(FaceKnobAssignment.inferredPage(cc: -1) == nil)
    }

    @Test("見出しラベル — 帯から引く（真下の 8 枠と同じ CC）、未確定は P?")
    func pageLabel() {
        // ⚠️⚠️ **見出しは帯（`KeystageKnobs`）から引く**（監査 2026-08-08 の B-2）。
        // 以前は席プールの分割で「P1 · CC1-6,8-9」と出ていて、**真下の 8 枠
        // （帯分割 = CC0-7）と食い違っていた**。見出しと中身が同じ源であること
        // が主張の本体
        for index in [0, 2, KnobPages.pageCount - 1] {
            #expect(
                FaceKnobAssignment.pageLabel(index)
                    == "P\(index + 1) · CC" + AssignList.compactRanges(KnobPages.page(index)),
                "P\(index + 1) が帯の席と食い違う")
        }
        // ⭐ **P1 = CC0-7 と読めること**が B-2 修正の目に見える成果。
        // ここだけは値を直書きする — 「帯の先頭 = 0」自体が主張
        #expect(FaceKnobAssignment.pageLabel(0) == "P1 · CC0-7")
        // 整形そのもの（連番は `-` で畳み、飛びは `,` で継ぐ）
        #expect(AssignList.compactRanges([1, 2, 3, 4, 5, 6, 8, 9]) == "1-6,8-9")
        #expect(FaceKnobAssignment.pageLabel(nil) == "P?")
        #expect(FaceKnobAssignment.pageLabel(KnobPages.pageCount) == "P?", "帯の外は P?")
        #expect(FaceKnobAssignment.pageLabel(99) == "P?", "範囲外も P?")
    }

    @Test("トレースからの材料抽出 — 横取り済みと素通し CC の両方、他は対象外")
    func keystageCCFromRoute() {
        #expect(MidiRoute.knob(cc: 5, value: 64).keystageCC == 5)
        #expect(MidiRoute.knob(cc: 128, value: 64).keystageCC == 128, "PB は拾って推定側で除外")
        #expect(
            MidiRoute.keyboard(status: 0xB0, data1: 34, data2: 10, hasTarget: true)
                .keystageCC == 34,
            "素通し CC も材料に拾う（帯の CC は実際には .knob で来る — B-7）")
        #expect(
            MidiRoute.keyboard(status: 0xB3, data1: 34, data2: 10, hasTarget: true)
                .keystageCC == 34, "チャンネル不問（Keystage のノブ ch は Scene 設定次第）")
        #expect(
            MidiRoute.keyboard(status: 0x90, data1: 60, data2: 100, hasTarget: true)
                .keystageCC == nil, "ノートは材料外")
        #expect(MidiRoute.drumKnob(cc: 80, value: 64).keystageCC == nil, "LPD8 側は対象外")
        #expect(MidiRoute.unassignedCh16(cc: 60, value: 0).keystageCC == nil, "ch16 は対象外")
        #expect(MidiRoute.nav(direction: 1).keystageCC == nil)
    }
}
