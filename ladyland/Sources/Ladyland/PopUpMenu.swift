//! **SwiftUI の再描画から独立した AppKit `NSMenu` ポップアップ**（fix-menu-stability）。
//!
//! macOS の SwiftUI `Menu { … Menu(vendor) { … } }` は、展開中に親 View の `body` が再評価されると
//! ブリッジが `NSMenuItem.submenu` を差し替え、ホバー中の二段目（メーカー別リスト等）が瞬時に閉じる。
//! 外部 MIDI Clock の BPM 揺れやメーターの publish で `body` は展開中も普通に回るので、
//! 「再評価を止める」ではなく **メニューを SwiftUI の外で持つ** ことで構造的に断つ:
//!
//! - クリックした瞬間に 1 回だけ `[PopUpMenuItem]` を作り、`NSMenu`（二段目以降の `submenu` 含む）を組んで
//!   `NSMenu.popUp(positioning:at:in:)` で開く。展開中に SwiftUI が何度 `body` を回しても、開いている `NSMenu` には触れない
//! - 見た目はラベル（CreoUI のチップ / カプセル）をそのまま使い、透明な `NSView` を **padding・背景込みの外周まで**
//!   重ねてクリックを受ける（`.popUpMenu { … }`）。右クリック版（`.contextPopUpMenu { … }`）は中のボタンを素通しする

import AppKit
import CreoUI
import SwiftUI

// MARK: - 項目モデル（純粋値。テストはここと `PopUpMenuBuilder` を見る）

/// `NSMenu` の 1 項目。閉包はメニュー選択時に `@MainActor` で 1 回だけ呼ばれる
struct PopUpMenuItem {
    enum Kind {
        case action(@MainActor () -> Void)
        case submenu([PopUpMenuItem])
        /// 押せない説明行（「インストールなし」など）
        case label
        case separator
    }

    var title: String
    var kind: Kind
    var isEnabled: Bool = true
    var isChecked: Bool = false

    static func action(
        _ title: String, checked: Bool = false, enabled: Bool = true, perform: @escaping @MainActor () -> Void
    ) -> PopUpMenuItem {
        PopUpMenuItem(title: title, kind: .action(perform), isEnabled: enabled, isChecked: checked)
    }

    static func submenu(_ title: String, enabled: Bool = true, checked: Bool = false, _ children: [PopUpMenuItem]) -> PopUpMenuItem {
        PopUpMenuItem(title: title, kind: .submenu(children), isEnabled: enabled, isChecked: checked)
    }

    static func label(_ title: String) -> PopUpMenuItem {
        PopUpMenuItem(title: title, kind: .label, isEnabled: false)
    }

    static let separator = PopUpMenuItem(title: "", kind: .separator)

    var children: [PopUpMenuItem]? {
        if case .submenu(let children) = kind { return children }
        return nil
    }

    var isSeparator: Bool {
        if case .separator = kind { return true }
        return false
    }
}

/// プラグインカタログ（音源 / MIDI FX / Audio FX）を **メーカー別 2 段** に並べる共通ロジック
enum PluginCatalogMenu {
    /// - メーカー名は昇順、メーカー内はカタログの並び順のまま
    /// - 空カタログは押せない `emptyHint` 1 行
    /// - `isChecked` に当たる項目（と、それを含むメーカー）にチェックを付ける
    static func items(
        _ catalog: [InstrumentComponent],
        emptyHint: String,
        isChecked: (InstrumentComponent) -> Bool = { _ in false },
        onPick: @escaping @MainActor (InstrumentComponent) -> Void
    ) -> [PopUpMenuItem] {
        guard !catalog.isEmpty else { return [.label(emptyHint)] }
        let grouped = Dictionary(grouping: catalog, by: \.manufacturer)
        return grouped.keys.sorted().map { vendor in
            let components = grouped[vendor] ?? []
            let children = components.map { comp in
                PopUpMenuItem.action(comp.name, checked: isChecked(comp)) { onPick(comp) }
            }
            return .submenu(vendor, checked: children.contains(where: \.isChecked), children)
        }
    }
}

extension PluginCatalogMenu {
    /// カタログの項目が、いま載っているプラグインと同じ AU か（差替メニューのチェック用）
    static func matches(_ comp: InstrumentComponent, _ node: PluginNode) -> Bool {
        comp.description.componentType == node.description.componentType
            && comp.description.componentSubType == node.description.componentSubType
            && comp.description.componentManufacturer == node.description.componentManufacturer
    }
}

/// トラック / Bus の出力先メニュー（Compose の操作バーと Play のチェーンバーで共通）
@MainActor
enum TrackRoutingMenu {
    static func outputItems(slot: InstrumentSlot, appState: AppState) -> [PopUpMenuItem] {
        [
            .action("Master", checked: slot.outputTarget == .master) { appState.setTrackOutput(slot, to: .master) },
            .separator,
        ] + appState.rack.buses.map { bus in
            .action(bus.busName, checked: slot.outputTarget == .bus(bus.index)) {
                appState.setTrackOutput(slot, to: .bus(bus.index))
            }
        }
    }

    /// Bus → Master / 別 Bus。循環になる行き先は押せない
    static func busOutputItems(bus: BusStrip, appState: AppState) -> [PopUpMenuItem] {
        [
            .action("Master", checked: bus.outputTarget == .master) { _ = appState.setBusOutput(bus.index, to: .master) },
            .separator,
        ] + appState.rack.buses.filter { $0.index != bus.index }.map { target in
            .action(
                target.busName, checked: bus.outputTarget == .bus(target.index),
                enabled: appState.rack.canRouteBusOutput(from: bus.index, to: target.index)
            ) {
                _ = appState.setBusOutput(bus.index, to: .bus(target.index))
            }
        }
    }
}

/// チェーンのチップ（右クリック）に共通する「前後に挿入 / 移動 / 削除」の並び
enum PluginChainMenus {
    static func insertAndMove(
        language: AppLanguage,
        catalog: [InstrumentComponent],
        onInsertBefore: @escaping @MainActor (InstrumentComponent) -> Void,
        onInsertAfter: @escaping @MainActor (InstrumentComponent) -> Void,
        onMoveEarlier: (@MainActor () -> Void)?,
        onMoveLater: (@MainActor () -> Void)?,
        onRemove: @escaping @MainActor () -> Void
    ) -> [PopUpMenuItem] {
        let empty = language.text("Nothing Installed", "インストールなし", "Nichts installiert")
        var items: [PopUpMenuItem] = [
            .separator,
            .submenu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …"),
                     PluginCatalogMenu.items(catalog, emptyHint: empty, onPick: onInsertBefore)),
            .submenu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …"),
                     PluginCatalogMenu.items(catalog, emptyHint: empty, onPick: onInsertAfter)),
        ]
        if let onMoveEarlier {
            items.append(.action(language.text("Move Earlier", "前へ移動", "Nach vorne"), perform: onMoveEarlier))
        }
        if let onMoveLater {
            items.append(.action(language.text("Move Later", "後ろへ移動", "Nach hinten"), perform: onMoveLater))
        }
        items += [.separator, .action(language.text("Remove", "削除", "Entfernen"), perform: onRemove)]
        return items
    }
}

// MARK: - NSMenu 組み立て

/// `NSMenuItem.target` は weak なので、閉包を持つ target は `representedObject`（strong）で項目に結びつける。
/// `popUp` の同期トラッキング中も、メニュー（= 呼び出し側のローカル変数）が生きている限り解放されない
@MainActor
final class PopUpMenuActionTarget: NSObject {
    let perform: @MainActor () -> Void

    init(_ perform: @escaping @MainActor () -> Void) {
        self.perform = perform
    }

    @objc func invoke(_ sender: Any?) {
        perform()
    }
}

@MainActor
enum PopUpMenuBuilder {
    static func makeMenu(_ items: [PopUpMenuItem], title: String = "") -> NSMenu {
        let menu = NSMenu(title: title)
        // validateMenuItem に任せず、項目自身の isEnabled をそのまま使う
        menu.autoenablesItems = false
        for item in items {
            menu.addItem(makeItem(item))
        }
        return menu
    }

    static func makeItem(_ item: PopUpMenuItem) -> NSMenuItem {
        switch item.kind {
        case .separator:
            return .separator()
        case .label:
            let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            menuItem.isEnabled = false
            menuItem.state = item.isChecked ? .on : .off
            return menuItem
        case .action(let perform):
            let target = PopUpMenuActionTarget(perform)
            let menuItem = NSMenuItem(title: item.title, action: #selector(PopUpMenuActionTarget.invoke(_:)), keyEquivalent: "")
            menuItem.target = target
            menuItem.representedObject = target
            menuItem.isEnabled = item.isEnabled
            menuItem.state = item.isChecked ? .on : .off
            return menuItem
        case .submenu(let children):
            let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            menuItem.submenu = makeMenu(children, title: item.title)
            menuItem.isEnabled = item.isEnabled
            menuItem.state = item.isChecked ? .on : .off
            return menuItem
        }
    }
}

// MARK: - アンカー NSView

enum PopUpMenuTrigger {
    /// 左クリック（どこを押しても）で、ラベルの直下にメニューを開く
    case primaryClick
    /// 右クリック / control-クリックだけを受ける（左クリックは中の SwiftUI ボタンへ素通し）
    case contextClick
}

/// 透明なクリック受け。メニューはクリック時に `makeItems` から 1 回だけ組む
final class PopUpMenuAnchorView: NSView {
    var trigger: PopUpMenuTrigger = .primaryClick
    var makeItems: (@MainActor () -> [PopUpMenuItem])?
    /// SwiftUI の `.disabled(_:)`（`environment.isEnabled`）。false の間はクリックを受けず、メニューも組まない
    var isEnabled: Bool = true
    /// 任意のヒット領域（`isFlipped == true` のローカル座標系）。異形パッドの外接矩形の角での誤爆を防ぐ
    var hitPath: CGPath?

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled else { return nil }
        guard let hit = super.hitTest(point) else { return nil }
        if let hitPath {
            let localPoint = convert(point, from: superview)
            guard hitPath.contains(localPoint) else { return nil }
        }
        switch trigger {
        case .primaryClick:
            return hit
        case .contextClick:
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return hit
            case .leftMouseDown, .leftMouseUp:
                return event.modifierFlags.contains(.control) ? hit : nil
            default:
                return nil
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        switch trigger {
        case .primaryClick:
            popUpBelow()
        case .contextClick:
            if event.modifierFlags.contains(.control) { popUpContext(with: event) } else { super.mouseDown(with: event) }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        switch trigger {
        case .contextClick: popUpContext(with: event)
        case .primaryClick: super.rightMouseDown(with: event)
        }
    }

    func builtMenu() -> NSMenu? {
        guard isEnabled else { return nil }
        guard let items = makeItems?(), !items.isEmpty else { return nil }
        return PopUpMenuBuilder.makeMenu(items)
    }

    private func popUpBelow() {
        guard let menu = builtMenu() else { return }
        // 同期モーダル。選択された項目の閉包は、この呼び出しの中で（main で）実行される
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 2), in: self)
    }

    private func popUpContext(with event: NSEvent) {
        guard let menu = builtMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

struct PopUpMenuAnchor: NSViewRepresentable {
    let trigger: PopUpMenuTrigger
    let help: String?
    var hitPath: CGPath?
    let items: @MainActor () -> [PopUpMenuItem]

    func makeNSView(context: Context) -> PopUpMenuAnchorView {
        let view = PopUpMenuAnchorView()
        apply(to: view, isEnabled: context.environment.isEnabled)
        return view
    }

    func updateNSView(_ view: PopUpMenuAnchorView, context: Context) {
        // 開いているメニューには触れない（次のクリックで組む材料を差し替えるだけ）
        apply(to: view, isEnabled: context.environment.isEnabled)
    }

    func apply(to view: PopUpMenuAnchorView, isEnabled: Bool) {
        view.isEnabled = isEnabled
        view.setAccessibilityEnabled(isEnabled)
        view.trigger = trigger
        view.hitPath = hitPath
        view.makeItems = items
        if view.toolTip != help { view.toolTip = help }
        view.setAccessibilityElement(trigger == .primaryClick)
        view.setAccessibilityRole(trigger == .primaryClick ? .menuButton : nil)
        view.setAccessibilityLabel(help)
    }
}

/// 旧 `Menu` + `.menuStyle(.borderlessButton)` が自動で付けていた ▾ を、AppKit 版でも同じく描く
struct PopUpMenuIndicator: View {
    @Environment(\.creoTheme) private var theme

    var body: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 7, weight: .semibold))
            .foregroundColor(theme.textTertiary)
    }
}

extension View {
    /// ラベルの右に ▾ を添える（`popUpMenu` を付けるチップの見た目を旧 `Menu` と揃える）
    func withPopUpMenuIndicator(spacing: CGFloat = 3) -> some View {
        HStack(spacing: spacing) {
            self
            PopUpMenuIndicator()
        }
    }

    /// このラベル全体（padding・背景込み）を、クリックで AppKit `NSMenu` を開くボタンにする。
    /// 項目はクリックの瞬間に `items()` から 1 回だけ組む（SwiftUI の再描画で閉じない）
    func popUpMenu(help: String? = nil, _ items: @escaping @MainActor () -> [PopUpMenuItem]) -> some View {
        overlay(PopUpMenuAnchor(trigger: .primaryClick, help: help, items: items))
    }

    /// `.contextMenu` の置き換え。右クリック / control-クリックだけを受け、左クリックは中のボタンへ素通し。
    /// `hitPath` を渡すとその Bezier 内部だけに右クリック反応を絞る（異形パッドの外接矩形角の誤爆防止）
    func contextPopUpMenu(hitPath: Path? = nil, _ items: @escaping @MainActor () -> [PopUpMenuItem]) -> some View {
        overlay(PopUpMenuAnchor(trigger: .contextClick, help: nil, hitPath: hitPath?.cgPath, items: items))
    }
}
