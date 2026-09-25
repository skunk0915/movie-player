import Cocoa
import AVKit
import AVFoundation
import UniformTypeIdentifiers

class MovieWindowController: NSWindowController, NSWindowDelegate {
    convenience init(url: URL? = nil) {
        let playerViewController = PlayerViewController()
        
        let windowStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        let windowRect = NSRect(x: 0, y: 0, width: 1000, height: 600)
        let win = NSWindow(contentRect: windowRect, styleMask: windowStyle, backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = NSColor.black
        win.setContentSize(NSSize(width: 1000, height: 600))
        win.center()
        win.title = "Movie Player"
        win.acceptsMouseMovedEvents = true
        win.contentViewController = playerViewController
        
        self.init(window: win)
        win.delegate = self
        
        if let url = url {
            playerViewController.open(url: url)
            win.isOpaque = false
            win.backgroundColor = NSColor.black.withAlphaComponent(0.0)
            win.title = url.lastPathComponent
            win.representedURL = url
        }
        
        win.makeKeyAndOrderFront(nil)
    }
    
    // Stop audio when window closes
    func windowWillClose(_ notification: Notification) {
        (contentViewController as? PlayerViewController)?.stopPlaybackAndClear()
        // Determine if this was the last window is handled by AppDelegate methods or automatic termination
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowControllers: Set<MovieWindowController> = []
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
        
        // Ensure "File > New" menu works if not present by default
        setupMenu()

        // Check command line arguments for movie files
        if pendingOpenURLs.isEmpty && CommandLine.arguments.count > 1 {
            for arg in CommandLine.arguments.dropFirst() {
                if !arg.starts(with: "-") {
                    let url = URL(fileURLWithPath: arg)
                    pendingOpenURLs.append(url)
                }
            }
        }

        // Open initial window if no files pending
        if pendingOpenURLs.isEmpty {
            createNewWindow()
        } else {
            // If app was launched by opening files, process them
            processPendingURLs()
        }
    }

    // Invoked when user opens files via Finder, Dock, or "Open With"
    func application(_ application: NSApplication, open urls: [URL]) {
        if !didFinishLaunch {
            pendingOpenURLs.append(contentsOf: urls)
        } else {
            for url in urls {
                createNewWindow(with: url)
            }
        }
    }
    
    private var didFinishLaunch = false
    private func processPendingURLs() {
        for url in pendingOpenURLs {
            createNewWindow(with: url)
        }
        pendingOpenURLs.removeAll()
        didFinishLaunch = true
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
        if !flag {
            createNewWindow()
        }
        return true
    }

    // Quit app when the last window is closed? User asked for "multiple window support", usually this implies standard macOS behavior:
    // keep running if no windows? Or quit if last closed?
    // Let's stick to standard modern app behavior: keep running? Or simpler: quit if last closed.
    // The previous code had "applicationShouldTerminateAfterLastWindowClosed -> true".
    // I will keep it true for now as it's a simple player.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
    
    @discardableResult
    func createNewWindow(with url: URL? = nil) -> MovieWindowController {
        let wc = MovieWindowController(url: url)
        windowControllers.insert(wc)
        
        // Observe close to remove from set
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: wc.window, queue: .main) { [weak self, weak wc] _ in
            guard let self, let wc else { return }
            self.windowControllers.remove(wc)
        }
        return wc
    }
    
    @objc func newDocument(_ sender: Any?) {
        createNewWindow()
    }
    
    private func setupMenu() {
        let menubar = NSMenu()
        NSApp.mainMenu = menubar
        
        // App Menu
        let appMenuItem = NSMenuItem()
        menubar.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Movie Player", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Movie Player", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        
        // File Menu
        let fileMenuItem = NSMenuItem()
        menubar.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "New Window", action: #selector(newDocument(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "Open…", action: #selector(openDocument(_:)), keyEquivalent: "o")
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    }
    
    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            .movie, .mpeg4Movie, .quickTimeMovie, .video,
            .audio, .mp3, .wav, .aiff, .mpeg4Audio
        ]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Open Media"
        
        if panel.runModal() == .OK {
            for url in panel.urls {
                createNewWindow(with: url)
            }
        }
    }
}
