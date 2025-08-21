import Cocoa
import AVKit
import AVFoundation

final class PlayerViewController: NSViewController {
    private let player = AVPlayer()
    private let playerView = AVPlayerView()

    private var timeObserverToken: Any?
    private var repeatStart: CMTime?
    private var repeatEnd: CMTime?

    // 0.2x to 10.0x in 0.2 steps
    private let allowedRates: [Float] = stride(from: 0.2 as Float, through: 10.0 as Float, by: 0.2).map { Float($0) }
    private var currentRateIndex: Int = 4 { // default 1.0x (0.2*5)
        didSet { currentRateIndex = max(0, min(currentRateIndex, allowedRates.count - 1)) }
    }

    private enum PlaybackDirection { case forward, backward }
    private var playbackDirection: PlaybackDirection = .forward
    private var isPingPongEnabled: Bool = true

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor

        playerView.player = player
        playerView.controlsStyle = .floating // overlay UI that appears on hover
        playerView.showsFullScreenToggleButton = true
        playerView.showsFrameSteppingButtons = true
        playerView.showsSharingServiceButton = false
        playerView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: view.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // Handle key events globally within the app window
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.handleKey(event: event) { return nil }
            return event
        }

        // AB repeat and ping-pong watcher
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] current in
            self?.handleLooping(at: current)
        }
    }

    deinit {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
    }

    func promptOpenFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .video]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Open Movie"

        let response = panel.runModal()
        if response == .OK, let url = panel.url {
            open(url: url)
        }
    }

    private func open(url: URL) {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral // preserve pitch when rate changes across a wider range
        player.replaceCurrentItem(with: item)
        playbackDirection = .forward
        setRateIndex(currentRateIndex)
        player.play()

        // Resize window to video's natural size
        resizeWindowToVideo(for: item.asset)
    }

    private func setRateIndex(_ index: Int) {
        currentRateIndex = index
        let baseRate = allowedRates[currentRateIndex]
        let signedRate: Float = (playbackDirection == .forward) ? baseRate : -baseRate
        player.rate = signedRate
        showHUD(text: String(format: "%.1fx", baseRate))
    }

    private func changeRate(by delta: Int) {
        setRateIndex(currentRateIndex + delta)
    }

    private func currentLoopRange() -> (start: CMTime, end: CMTime)? {
        if let a = repeatStart, let b = repeatEnd, b > a {
            return (a, b)
        }
        guard let item = player.currentItem else { return nil }
        let duration = item.duration
        guard duration.isNumeric && duration.seconds.isFinite else { return nil }
        return (CMTime.zero, duration)
    }

    private func handleLooping(at current: CMTime) {
        guard let range = currentLoopRange() else { return }
        let a = range.start
        let b = range.end
        let epsilon = CMTime(seconds: 0.02, preferredTimescale: 600)

        if isPingPongEnabled {
            switch playbackDirection {
            case .forward:
                if current >= CMTimeSubtract(b, epsilon) {
                    playbackDirection = .backward
                    // Nudge inside the boundary and reverse
                    let target = CMTimeSubtract(b, epsilon)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    let baseRate = allowedRates[currentRateIndex]
                    player.rate = -baseRate
                }
            case .backward:
                if current <= CMTimeAdd(a, epsilon) {
                    playbackDirection = .forward
                    let target = CMTimeAdd(a, epsilon)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    let baseRate = allowedRates[currentRateIndex]
                    player.rate = baseRate
                }
            }
        } else {
            // Normal AB repeat (forward only)
            if current >= b {
                let target = CMTimeAdd(a, epsilon)
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                if player.rate <= 0 {
                    playbackDirection = .forward
                    player.rate = allowedRates[currentRateIndex]
                }
            }
        }
    }

    private func handleKey(event: NSEvent) -> Bool {
        // Allow Option/Shift so JIS keyboards can input '[' and ']' (Option+8/9)
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            return false
        }
        guard let chars = event.characters, let first = chars.first else { return false }

        switch first {
        case "z":
            changeRate(by: -1)
            return true
        case "c":
            changeRate(by: +1)
            return true
        case "x":
            // reset to 1.0x
            if let idx = allowedRates.firstIndex(of: 1.0) {
                setRateIndex(idx)
            } else {
                setRateIndex(4) // fallback to index for 1.0x
            }
            return true
        case "[":
            setRepeatStart()
            return true
        case "]":
            setRepeatEnd()
            return true
        case "/":
            clearRepeat()
            return true
        default:
            return false
        }
    }

    private func setRepeatStart() {
        let now = player.currentTime()
        repeatStart = now
        if let b = repeatEnd, b <= now { repeatEnd = nil }
        showHUD(text: "A: " + timeString(from: now))
    }

    private func setRepeatEnd() {
        guard let a = repeatStart else {
            NSSound.beep()
            showHUD(text: "Set A first")
            return
        }
        let now = player.currentTime()
        if now <= a {
            NSSound.beep()
            showHUD(text: "B must be > A")
            return
        }
        repeatEnd = now
        showHUD(text: "B: " + timeString(from: now))
    }

    private func clearRepeat() {
        repeatStart = nil
        repeatEnd = nil
        showHUD(text: "AB cleared")
    }

    private func resizeWindowToVideo(for asset: AVAsset) {
        asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self] in
            guard let self else { return }
            var natural = CGSize(width: 960, height: 540)
            var error: NSError?
            let status = asset.statusOfValue(forKey: "tracks", error: &error)
            if status == .loaded {
                if let track = asset.tracks(withMediaType: .video).first {
                    let transformed = track.naturalSize.applying(track.preferredTransform)
                    natural = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                }
            }
            DispatchQueue.main.async {
                guard let window = self.view.window else { return }
                // Fit within the visible screen
                let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1680, height: 1050)
                let maxSize = CGSize(width: visible.width * 0.9, height: visible.height * 0.9)
                let scale = min(1.0, min(maxSize.width / natural.width, maxSize.height / natural.height))
                let finalSize = CGSize(width: max(320, natural.width * scale), height: max(180, natural.height * scale))
                window.setContentSize(finalSize)
                window.center()
            }
        }
    }

    private func timeString(from time: CMTime) -> String {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite else { return "--:--" }
        let h = Int(seconds) / 3600
        let m = (Int(seconds) % 3600) / 60
        let s = Int(seconds) % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%02d:%02d", m, s)
        }
    }

    // Simple on-screen display label
    private var hudLabel: NSTextField?
    private var hudHideWorkItem: DispatchWorkItem?

    private func showHUD(text: String) {
        if hudLabel == nil {
            let label = NSTextField(labelWithString: "")
            label.textColor = .white
            label.backgroundColor = NSColor.black.withAlphaComponent(0.6)
            label.font = .monospacedSystemFont(ofSize: 18, weight: .medium)
            label.alignment = .center
            label.wantsLayer = true
            label.layer?.cornerRadius = 8
            label.layer?.masksToBounds = true
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -40),
                label.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: 80)
            ])
            hudLabel = label
        }
        hudLabel?.stringValue = text
        hudLabel?.isHidden = false

        hudHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hudLabel?.isHidden = true }
        hudHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }
}

// Explicit application entry point and run loop
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
