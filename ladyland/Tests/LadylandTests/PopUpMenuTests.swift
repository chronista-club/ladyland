// fix-menu-stability: SwiftUI の Menu ブリッジから独立した NSMenu ポップアップの組み立て
import AppKit
import AudioToolbox
import Testing
@testable import Ladyland

@Suite("PopUpMenu — メーカー別カタログと NSMenu 組み立て")
@MainActor
struct PopUpMenuTests {
    private func comp(_ name: String, _ vendor: String) -> InstrumentComponent {
        InstrumentComponent(
            name: name, manufacturer: vendor,
            description: AudioComponentDescription(
                componentType: kAudioUnitType_Effect, componentSubType: 0, componentManufacturer: 0,
                componentFlags: 0, componentFlagsMask: 0))
    }

    private func fire(_ item: NSMenuItem) {
        guard let action = item.action, let target = item.target as? NSObject else {
            Issue.record("target / action が配線されていない: \(item.title)")
            return
        }
        _ = target.perform(action, with: item)
    }

    @Test("空カタログは押せない説明行 1 つだけ")
    func emptyCatalog() {
        let items = PluginCatalogMenu.items([], emptyHint: "インストールなし") { _ in }
        #expect(items.count == 1)
        #expect(items[0].title == "インストールなし")
        #expect(!items[0].isEnabled)
        let menu = PopUpMenuBuilder.makeMenu(items)
        #expect(menu.items.count == 1)
        #expect(!menu.items[0].isEnabled)
    }

    @Test("メーカーは昇順の 2 段サブメニュー、メーカー内はカタログ順")
    func groupsByVendorSorted() {
        let catalog = [comp("Zeta", "Valhalla"), comp("Pro-Q", "FabFilter"), comp("Alpha", "Valhalla"), comp("AUDelay", "Apple")]
        let items = PluginCatalogMenu.items(catalog, emptyHint: "-") { _ in }
        #expect(items.map(\.title) == ["Apple", "FabFilter", "Valhalla"])
        #expect(items[2].children?.map(\.title) == ["Zeta", "Alpha"])

        let menu = PopUpMenuBuilder.makeMenu(items)
        #expect(menu.items.map(\.title) == ["Apple", "FabFilter", "Valhalla"])
        let valhalla = try? #require(menu.items[2].submenu)
        #expect(valhalla?.items.map(\.title) == ["Zeta", "Alpha"])
    }

    @Test("チェックは項目とそれを含むメーカーに付く")
    func checkmarks() {
        let catalog = [comp("Pro-Q", "FabFilter"), comp("Pro-C", "FabFilter"), comp("AUDelay", "Apple")]
        let items = PluginCatalogMenu.items(catalog, emptyHint: "-", isChecked: { $0.name == "Pro-C" }) { _ in }
        let menu = PopUpMenuBuilder.makeMenu(items)
        #expect(menu.items[0].state == .off)  // Apple
        #expect(menu.items[1].state == .on)  // FabFilter
        #expect(menu.items[1].submenu?.items.map(\.state) == [.off, .on])
    }

    @Test("選んだ項目の閉包が呼ばれ、target は項目が保持している")
    func pickInvokesClosure() throws {
        var picked: [String] = []
        let catalog = [comp("Pro-Q", "FabFilter"), comp("AUDelay", "Apple")]
        let menu = PopUpMenuBuilder.makeMenu(PluginCatalogMenu.items(catalog, emptyHint: "-") { picked.append($0.name) })
        let fabfilter = try #require(menu.items[1].submenu)
        // target は weak。representedObject が保持しているので、ここまで生きている
        #expect(fabfilter.items[0].target != nil)
        // swift test には NSApp が無いので sendAction を経ず、target/action の配線を直接たどる
        fire(fabfilter.items[0])
        #expect(picked == ["Pro-Q"])
    }

    @Test("区切り線・無効・チェック・入れ子サブメニューをそのまま NSMenu に写す")
    func generalStructure() throws {
        var fired = 0
        let items: [PopUpMenuItem] = [
            .action("Master", checked: true) { fired += 1 },
            .separator,
            .action("Bus 2", enabled: false) { fired += 1 },
            .submenu("Archived", [.submenu("archived-studio", [.action("Open") {}, .action("Unarchive", enabled: false) {}])]),
        ]
        let menu = PopUpMenuBuilder.makeMenu(items)
        #expect(!menu.autoenablesItems)
        #expect(menu.items.count == 4)
        #expect(menu.items[0].state == .on)
        #expect(menu.items[1].isSeparatorItem)
        #expect(!menu.items[2].isEnabled)
        let inner = try #require(menu.items[3].submenu?.items.first?.submenu)
        #expect(inner.items.map(\.title) == ["Open", "Unarchive"])
        #expect(inner.items.map(\.isEnabled) == [true, false])
        fire(menu.items[0])
        #expect(fired == 1)
    }

    @Test("押せない説明行でもチェックは NSMenu に写る（アーカイブ済み・閲覧中の行）")
    func labelKeepsCheckmark() {
        var current = PopUpMenuItem.label("archived-studio（アーカイブ済み・閲覧中）")
        current.isChecked = true
        let menu = PopUpMenuBuilder.makeMenu([current, .label("（なし）")])
        #expect(!menu.items[0].isEnabled)
        #expect(menu.items[0].state == .on)
        #expect(menu.items[1].state == .off)
    }

    @Test("SwiftUI の isEnabled = false はアンカーに伝わり、クリックを受けずメニューも組まない")
    func disabledAnchorIgnoresClicks() {
        let view = PopUpMenuAnchorView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        let anchor = PopUpMenuAnchor(trigger: .primaryClick, help: nil) { [.action("Master") {}] }
        anchor.apply(to: view, isEnabled: true)
        #expect(view.isEnabled)
        #expect(view.hitTest(NSPoint(x: 10, y: 10)) === view)
        #expect(view.builtMenu() != nil)

        anchor.apply(to: view, isEnabled: false)
        #expect(!view.isEnabled)
        #expect(!view.isAccessibilityEnabled())
        #expect(view.hitTest(NSPoint(x: 10, y: 10)) == nil)
        #expect(view.builtMenu() == nil)
    }
}
