import AppKit

/// A disposable foreground app for context_bench.py --native. Launch
/// Koe itself for each probe, so the real app's Accessibility grant applies.
@MainActor
final class FocusFixture: NSObject, NSApplicationDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
        styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    private let text = NSTextView(frame: NSRect(x: 15, y: 95, width: 390, height: 65))
    private let password = NSSecureTextField(frame: NSRect(x: 15, y: 15, width: 390, height: 26))
    private let previous = NSWorkspace.shared.frontmostApplication

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Example.swift"
        window.isRestorable = false
        let neighbor = NSTextField(frame: NSRect(x: 15, y: 55, width: 390, height: 26))
        neighbor.stringValue = "NeighborTextShouldNotBeCaptured"
        password.stringValue = "synthetic"
        text.isRichText = false
        for view in [text, neighbor, password] as [NSView] { window.contentView?.addSubview(view) }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            await probe()
            if window.isKeyWindow { previous?.activate(options: []) }
            NSApp.terminate(nil)
        }
    }

    private func probe() async {
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let koe = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Koe.app")
        // The emoji occupies two UTF-16 units, one displayed character.
        text.string = "Hello 🌎 fetchUserProfile today"
        let name = (text.string as NSString).range(of: "fetchUserProfile")
        for key in ["caret", "selection", "oversize", "secure"] {
            guard window.isKeyWindow else { return }
            switch key {
            case "caret":
                window.makeFirstResponder(text)
                text.setSelectedRange(NSRange(location: name.location, length: 0))
            case "selection":
                text.setSelectedRange(name)
            case "oversize":
                text.string = String(repeating: "abc", count: 700)
                text.setSelectedRange(NSRange(location: 25, length: 2050))
            default:
                window.makeFirstResponder(password)
            }
            try? await Task.sleep(for: .milliseconds(80))
            guard window.isKeyWindow,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            else { return }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            child.arguments = [
                "-W", "-n", "-g", "--stdout", folder.appendingPathComponent(key + ".json").path,
                koe.path, "--args", "--bench-ax"
            ]
            do { try child.run() } catch { return }
            for _ in 0..<125 {
                guard child.isRunning else { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            if child.isRunning { child.terminate(); return }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let fixture = FocusFixture()
    app.setActivationPolicy(.regular)
    app.delegate = fixture
    app.run()
}
