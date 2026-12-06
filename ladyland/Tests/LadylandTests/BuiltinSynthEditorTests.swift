import AppKit
import SwiftUI
import Testing
@testable import Ladyland

@MainActor
struct BuiltinSynthEditorTests {
    @Test(arguments: [false, true]) func editorFitsFocusPane(fm: Bool) async throws {
        let synth: BuiltinSynthAU = try fm
            ? LadyFM(componentDescription: LadyFM.registeredDescription)
            : LadySynth(componentDescription: LadySynth.registeredDescription)
        let controller = await withCheckedContinuation { continuation in
            synth.requestViewController { continuation.resume(returning: $0) }
        }
        let editor = try #require(controller)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 620),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = FocusPaneContainerView(frame: NSRect(x: 0, y: 0, width: 440, height: 620))
        window.contentView = container
        editor.view.setFrameSize(editor.preferredContentSize)
        container.host(editor.view, audioUnit: synth)
        defer { container.host(nil); window.contentViewController = nil; window.close() }
        for width: CGFloat in [440, 760, 356, 440] {
            container.setFrameSize(NSSize(width: width, height: 620))
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            let fitted = editor.view.convert(editor.view.bounds, to: container)
            #expect(fitted.width > 0 && fitted.height > 0)
            #expect(fitted.minX >= -1 && fitted.maxX <= container.bounds.width + 1)
            #expect(fitted.minY >= -1 && fitted.maxY <= container.bounds.height + 1)
        }
        container.host(nil)
        // Optional offscreen visual evidence. Never shows/installs the app.
        if let path = ProcessInfo.processInfo.environment["LADYLAND_SYNTH_PREVIEWS"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for language in AppLanguage.allCases {
                let host = NSHostingController(rootView: ThemedRoot {
                    BuiltinSynthView(synth: synth).environment(\.appLanguage, language)
                })
                host.sizingOptions = []
                window.contentViewController = host
                window.setContentSize(NSSize(width: 440, height: 740))
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                let bitmap = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("\(fm ? "fm" : "mpe")-\(language.rawValue).png"))
            }
        }
    }
}
