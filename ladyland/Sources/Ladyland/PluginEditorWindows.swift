//! AU プラグイン画面のウィンドウ管理（design/06 §2・§4・§8 追補・design/17 UUID 個体管理）。
//!
//! VC は 1 インスタンスにつき一度しか取れない制約を守るため、スロット番号ではなく
//! プラグイン個体 `PluginNode.id (UUID)` をキーにウィンドウと VC を強参照管理する。
//! スロット入替やスタック順序変更では UUID が変わらないため、辞書スワップ不要で VC が維持される。

import AppKit
import AVFoundation
import CoreAudioKit

@MainActor
final class PluginEditorWindows: NSObject, NSWindowDelegate {
    private var windows: [UUID: NSWindow] = [:]
    private var parkedOffscreen: Set<UUID> = []
    private var requesting: Set<UUID> = []
    private var promoteWhenReady: Set<UUID> = []
    private var descriptions: [UUID: AudioComponentDescription] = [:]
    private var controllers: [UUID: NSViewController] = [:]
    private var lentToFocus: Set<UUID> = []
    private var savedContentSizes: [UUID: NSSize] = [:]
    private var slotHints: [UUID: Int] = [:]

    /// ノード単位の VC 準備完了通知
    var onNodeViewReady: ((UUID) -> Void)?

    /// 既存互換のスロット単位通知
    var onViewReady: ((Int) -> Void)?

    var thumbnails: PluginThumbnailStore?
    var onEditorHidden: (() -> Void)?

    // MARK: - PluginNode 単位の主 API

    func borrowFocusPaneView(for node: PluginNode, slotIndex: Int? = nil) -> NSView? {
        let id = node.id
        if let slotIndex { slotHints[id] = slotIndex }
        if lentToFocus.contains(id) { return controllers[id]?.view }
        if isOpenOnScreen(id) { return nil }
        guard let vc = controllers[id], let window = windows[id] else {
            if !requesting.contains(id) {
                acquireWindow(for: node, visible: false)
            }
            return nil
        }
        let currentSize = window.contentLayoutRect.size
        if currentSize.width > 1 && currentSize.height > 1 {
            savedContentSizes[id] = currentSize
        }
        window.orderOut(nil)
        window.contentView = NSView()
        // FocusPane に渡す前に preferredContentSize へ戻し、responsive AU の nativeSize が前回サイズへドリフトしないようにする
        if vc.preferredContentSize.width > 0 && vc.preferredContentSize.height > 0 {
            vc.view.setFrameSize(vc.preferredContentSize)
        }
        lentToFocus.insert(id)
        return vc.view
    }

    func reclaimFocusPaneView(_ nodeID: UUID) {
        guard lentToFocus.remove(nodeID) != nil,
              let vc = controllers[nodeID], let window = windows[nodeID]
        else { return }
        vc.view.removeFromSuperview()
        if let restored = savedContentSizes[nodeID] {
            vc.view.setFrameSize(restored)
        } else if vc.preferredContentSize.width > 0 && vc.preferredContentSize.height > 0 {
            vc.view.setFrameSize(vc.preferredContentSize)
        }
        // FocusPane は自前で枠を当てるため追従を切っている。contentViewController の代入でも AppKit が戻すが、
        // その振る舞いに頼らず明示する
        vc.view.autoresizingMask = [.width, .height]
        window.contentViewController = vc
    }

    func open(for node: PluginNode, slotIndex: Int? = nil) {
        let id = node.id
        if let slotIndex { slotHints[id] = slotHints[id] ?? slotIndex }
        if lentToFocus.contains(id) { reclaimFocusPaneView(id) }
        if let window = windows[id] {
            if parkedOffscreen.remove(id) != nil {
                window.center()
            }
            window.makeKeyAndOrderFront(nil)
            scheduleCapture(of: window, desc: descriptions[id], after: 0.3)
            return
        }
        if requesting.contains(id) {
            promoteWhenReady.insert(id)
            return
        }
        acquireWindow(for: node, visible: true)
    }

    func refreshThumbnail(for node: PluginNode, slotIndex: Int? = nil) {
        let id = node.id
        if let slotIndex { slotHints[id] = slotIndex }
        if let window = windows[id] {
            scheduleCapture(of: window, desc: descriptions[id], after: 0.5)
            return
        }
        guard !requesting.contains(id) else { return }
        acquireWindow(for: node, visible: false)
    }

    func isOpenOnScreen(_ nodeID: UUID) -> Bool {
        guard let window = windows[nodeID] else { return false }
        return window.isVisible && !parkedOffscreen.contains(nodeID)
    }

    func close(for nodeID: UUID) {
        lentToFocus.remove(nodeID)
        savedContentSizes.removeValue(forKey: nodeID)
        controllers.removeValue(forKey: nodeID)
        slotHints.removeValue(forKey: nodeID)
        requesting.remove(nodeID)
        promoteWhenReady.remove(nodeID)
        guard let window = windows[nodeID] else { return }
        window.delegate = nil
        window.close()
        windows.removeValue(forKey: nodeID)
        parkedOffscreen.remove(nodeID)
        descriptions.removeValue(forKey: nodeID)
    }

    func closeAll(for slot: InstrumentSlot) {
        for node in slot.allNodes {
            close(for: node.id)
        }
    }

    // MARK: - InstrumentSlot 既存互換ラッパー（フォーカス中ノードへ委譲）

    func borrowFocusPaneView(for slot: InstrumentSlot) -> NSView? {
        guard let node = slot.focusedNode else { return nil }
        return borrowFocusPaneView(for: node, slotIndex: slot.index)
    }

    func reclaimFocusPaneView(_ slotIndex: Int) {
        for (id, hint) in slotHints where hint == slotIndex && lentToFocus.contains(id) {
            reclaimFocusPaneView(id)
        }
    }

    func open(for slot: InstrumentSlot) {
        guard let node = slot.focusedNode else { return }
        open(for: node, slotIndex: slot.index)
    }

    func refreshThumbnail(for slot: InstrumentSlot) {
        guard let node = slot.focusedNode else { return }
        refreshThumbnail(for: node, slotIndex: slot.index)
    }

    func isOpenOnScreen(_ slotIndex: Int) -> Bool {
        slotHints.contains { id, hint in
            hint == slotIndex && isOpenOnScreen(id)
        }
    }

    func isOpenOnScreen(for slot: InstrumentSlot) -> Bool {
        guard let node = slot.focusedNode else { return false }
        return isOpenOnScreen(node.id)
    }

    func swap(_ a: Int, _ b: Int) {
        guard a != b else { return }
        for (id, hint) in slotHints {
            if hint == a {
                slotHints[id] = b
            } else if hint == b {
                slotHints[id] = a
            }
        }
    }

    func close(for slotIndex: Int) {
        let matching = slotHints.filter { $0.value == slotIndex }.map(\.key)
        for id in matching {
            close(for: id)
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let id = windows.first(where: { $0.value === sender })?.key {
            if let desc = descriptions[id], let view = sender.contentViewController?.view {
                thumbnails?.capture(view: view, for: desc)
            }
        }
        sender.orderOut(nil)
        onEditorHidden?()
        return false
    }

    // MARK: - 内部

    private func acquireWindow(for node: PluginNode, visible: Bool) {
        let auAudioUnit = node.auAudioUnit
        let desc = node.description
        let title = node.name
        let id = node.id
        requesting.insert(id)

        auAudioUnit.requestViewController { [weak self] viewController in
            DispatchQueue.main.async {
                guard let self else { return }
                // close(for:) 済み（Workspace 切替・複製など）の遅れて届いた VC は捨てる — 孤児ウィンドウや
                // 同じ UUID の別ノードへ死んだ VC を紐付けない（Santa R2-5）
                guard self.requesting.remove(id) != nil else {
                    _ = self.promoteWhenReady.remove(id)
                    return
                }
                let promoted = self.promoteWhenReady.remove(id) != nil
                let wantsVisible = visible || promoted

                guard let viewController else {
                    if wantsVisible {
                        NSLog("editor: %@ は画面を提供しない", title)
                    }
                    return
                }
                let window = NSWindow(contentViewController: viewController)
                window.title = title
                window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                window.isReleasedWhenClosed = false
                window.delegate = self
                if wantsVisible {
                    window.makeKeyAndOrderFront(nil)
                } else {
                    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                    window.orderBack(nil)
                    self.parkedOffscreen.insert(id)
                }
                self.windows[id] = window
                self.controllers[id] = viewController
                self.descriptions[id] = desc
                self.onNodeViewReady?(id)
                if let slotIndex = self.slotHints[id] {
                    self.onViewReady?(slotIndex)
                }

                self.scheduleCapture(of: window, desc: desc, after: wantsVisible ? 0.8 : 1.2)

                if !wantsVisible {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, self.parkedOffscreen.contains(id),
                              self.windows[id] === window else { return }
                        window.orderOut(nil)
                    }
                }
            }
        }
    }

    private func scheduleCapture(
        of window: NSWindow, desc: AudioComponentDescription?, after delay: TimeInterval
    ) {
        guard let desc else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let view = window.contentViewController?.view else { return }
            self?.thumbnails?.capture(view: view, for: desc)
        }
    }
}
