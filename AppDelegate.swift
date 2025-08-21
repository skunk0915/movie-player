import Cocoa
import AVKit
import AVFoundation

class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var playerViewController: PlayerViewController!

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
        let windowRect = NSRect(x: 0, y: 0, width: 960, height: 540)
        window = NSWindow(contentRect: windowRect, styleMask: windowStyle, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.0) // transparent so overlay controls don't hide video
        window.center()
        window.title = "Movie Player"
        window.contentViewController = playerViewController
        window.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.async { [weak self] in
            self?.playerViewController.promptOpenFile()
        }
    }
}
