//! ミキサーストリップの `FX n` メニュー（Track / Bus / Master のインサート一覧 + 追加）。
//! Mix ドック（`BottomStageDockView`）と X-Touch 面（`XTouchSurfaceView`）で共通。
//! 3〜4 段の入れ子（ノード ▸ この前に挿入 ▸ メーカー ▸ 製品）を AppKit `NSMenu` で開く（fix-menu-stability）

import SwiftUI

@MainActor
enum InsertsMenu {
    static func track(
        slot: InstrumentSlot, appState: AppState, language: AppLanguage, isPerformanceLocked: Bool
    ) -> [PopUpMenuItem] {
        let rack = appState.rack
        let empty = language.text("Nothing Installed", "インストールなし", "Nichts installiert")
        var items: [PopUpMenuItem] = []
        for (idx, node) in slot.midiFXNodes.enumerated() {
            items.append(nodeMenu(
                "[MIDI] \(node.name)", node: node, language: language, isPerformanceLocked: isPerformanceLocked,
                open: { appState.openEditor(for: node, slotIndex: slot.index) },
                toggleBypass: { appState.togglePluginBypass(node, in: slot) },
                insert: (rack.midiFXCatalog,
                         { appState.insertMIDIFX($0, into: slot, at: idx) },
                         { appState.insertMIDIFX($0, into: slot, at: idx + 1) }),
                remove: { appState.removePlugin(node, from: slot) }))
        }
        if let inst = slot.instrumentNode {
            items.append(nodeMenu(
                "[INST] \(inst.name)", node: inst, language: language, isPerformanceLocked: isPerformanceLocked,
                open: { appState.openEditor(for: inst, slotIndex: slot.index) },
                toggleBypass: nil, insert: nil,
                remove: { appState.removePlugin(inst, from: slot) }))
        }
        for (idx, node) in slot.audioFXNodes.enumerated() {
            items.append(nodeMenu(
                "[FX] \(node.name)", node: node, language: language, isPerformanceLocked: isPerformanceLocked,
                open: { appState.openEditor(for: node, slotIndex: slot.index) },
                toggleBypass: { appState.togglePluginBypass(node, in: slot) },
                insert: (rack.audioFXCatalog,
                         { appState.insertAudioFX($0, into: slot, at: idx) },
                         { appState.insertAudioFX($0, into: slot, at: idx + 1) }),
                remove: { appState.removePlugin(node, from: slot) }))
        }
        guard !isPerformanceLocked else { return items }
        if !items.isEmpty { items.append(.separator) }
        items += [
            .submenu(language.text("+ MIDI FX", "+ MIDI FX", "+ MIDI-FX"),
                     PluginCatalogMenu.items(rack.midiFXCatalog, emptyHint: empty) { appState.insertMIDIFX($0, into: slot) }),
            .submenu(language.text("+ Instrument", "+ 音源", "+ Instrument"),
                     PluginCatalogMenu.items(rack.catalog, emptyHint: empty) { appState.load($0, into: slot) }),
            .submenu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX"),
                     PluginCatalogMenu.items(rack.audioFXCatalog, emptyHint: empty) { appState.insertAudioFX($0, into: slot) }),
        ]
        return items
    }

    static func bus(bus: BusStrip, appState: AppState, language: AppLanguage, isPerformanceLocked: Bool) -> [PopUpMenuItem] {
        let catalog = appState.rack.audioFXCatalog
        let empty = language.text("No Audio FX Installed", "Audio FX なし", "Keine Audio-FX installiert")
        var items: [PopUpMenuItem] = bus.audioFXNodes.enumerated().map { idx, node in
            nodeMenu(
                node.name, node: node, language: language, isPerformanceLocked: isPerformanceLocked,
                open: { appState.openEditor(for: node, slotIndex: nil) },
                toggleBypass: { appState.togglePluginBypass(node, in: bus) },
                insert: (catalog,
                         { appState.insertBusAudioFX($0, into: bus, at: idx) },
                         { appState.insertBusAudioFX($0, into: bus, at: idx + 1) }),
                remove: { appState.removePlugin(node, from: bus) })
        }
        guard !isPerformanceLocked else { return items }
        if !items.isEmpty { items.append(.separator) }
        items.append(.submenu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX"),
                              PluginCatalogMenu.items(catalog, emptyHint: empty) { appState.insertBusAudioFX($0, into: bus) }))
        return items
    }

    static func master(master: MasterStrip, appState: AppState, language: AppLanguage, isPerformanceLocked: Bool) -> [PopUpMenuItem] {
        let catalog = appState.rack.audioFXCatalog
        let empty = language.text("No Audio FX Installed", "Audio FX なし", "Keine Audio-FX installiert")
        var items: [PopUpMenuItem] = master.audioFXNodes.enumerated().map { idx, node in
            nodeMenu(
                node.name, node: node, language: language, isPerformanceLocked: isPerformanceLocked,
                open: { appState.openEditor(for: node, slotIndex: nil) },
                toggleBypass: { appState.toggleMasterPluginBypass(node) },
                insert: (catalog,
                         { appState.insertMasterAudioFX($0, at: idx) },
                         { appState.insertMasterAudioFX($0, at: idx + 1) }),
                remove: { appState.removeMasterPlugin(node) })
        }
        guard !isPerformanceLocked else { return items }
        if !items.isEmpty { items.append(.separator) }
        items.append(.submenu(language.text("+ Master FX", "+ Master FX", "+ Master-FX"),
                              PluginCatalogMenu.items(catalog, emptyHint: empty) { appState.insertMasterAudioFX($0) }))
        return items
    }

    /// 1 ノード分のサブメニュー（開く / Bypass / 前後に挿入 / 削除）
    private static func nodeMenu(
        _ title: String,
        node: PluginNode,
        language: AppLanguage,
        isPerformanceLocked: Bool,
        open: @escaping @MainActor () -> Void,
        toggleBypass: (@MainActor () -> Void)?,
        insert: (catalog: [InstrumentComponent],
                 before: @MainActor (InstrumentComponent) -> Void,
                 after: @MainActor (InstrumentComponent) -> Void)?,
        remove: @escaping @MainActor () -> Void
    ) -> PopUpMenuItem {
        var children: [PopUpMenuItem] = [
            .action(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen"), perform: open),
        ]
        if let toggleBypass {
            children.append(.action(
                node.bypassed ? language.text("Enable", "有効化", "Aktivieren") : language.text("Bypass", "バイパス", "Bypass"),
                perform: toggleBypass))
        }
        if !isPerformanceLocked {
            children.append(.separator)
            if let insert {
                let empty = language.text("Nothing Installed", "インストールなし", "Nichts installiert")
                children.append(.submenu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …"),
                                         PluginCatalogMenu.items(insert.catalog, emptyHint: empty, onPick: insert.before)))
                children.append(.submenu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …"),
                                         PluginCatalogMenu.items(insert.catalog, emptyHint: empty, onPick: insert.after)))
                children.append(.separator)
            }
            children.append(.action(language.text("Remove", "削除", "Entfernen"), perform: remove))
        }
        return .submenu(title, children)
    }
}
