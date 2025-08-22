import Cocoa
import AVKit
import AVFoundation

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var playerViewController: PlayerViewController!
    private var pendingOpenURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Set app icon from icon.png if present
        if let url = Bundle.main.url(forResource: "icon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        } else {
            let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let pngURL = cwdURL.appendingPathComponent("icon.png")
            if let image = NSImage(contentsOf: pngURL) {
                NSApp.applicationIconImage = image
            }
        }
        playerViewController = PlayerViewController()

        let windowStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        let windowRect = NSRect(x: 0, y: 0, width: 1000, height: 600)
        window = NSWindow(contentRect: windowRect, styleMask: windowStyle, backing: .buffered, defer: false)
        window.delegate = self
        window.isOpaque = false
        window.backgroundColor = NSColor.black // opaque while no video
        window.setContentSize(NSSize(width: 1000, height: 600))
        window.center()
        window.title = "Movie Player"
        window.contentViewController = playerViewController
        window.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)

        // If app was launched by opening a file, play it
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let first = self.pendingOpenURLs.first {
                self.pendingOpenURLs.removeAll()
                self.playerViewController.open(url: first)
                // After opening, allow transparent background so overlays don't hide video
                self.window.isOpaque = false
                self.window.backgroundColor = NSColor.black.withAlphaComponent(0.0)
            }
        }
    }

    // Invoked when user opens files via Finder, Dock, or "Open With"
    func application(_ application: NSApplication, open urls: [URL]) {
        if playerViewController != nil, let first = urls.first {
            playerViewController.open(url: first)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    // Older variants for completeness
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        application(sender, open: [url])
        return true
    }

    func application(_ app: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        application(app, open: urls)
        app.reply(toOpenOrPrint: .success)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    // Stop audio when window closes
    func windowWillClose(_ notification: Notification) {
        playerViewController.stopPlaybackAndClear()
    }

    // Quit app when the last window is closed (red button)
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}
