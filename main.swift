import Cocoa
import AVKit
import AVFoundation
import UniformTypeIdentifiers

final class PlayerViewController: NSViewController {
    private let player = AVPlayer()
    private let playerView = AVPlayerView()
    private var audioDisplayView: AudioDisplayView?

    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var boundaryObserver: Any?
    private var repeatStart: CMTime?
    private var repeatEnd: CMTime?

    // 0.2x to 10.0x in 0.2 steps
    private let allowedRates: [Float] = stride(from: 0.2 as Float, through: 10.0 as Float, by: 0.2).map { Float($0) }
    private var currentRateIndex: Int = 4 { // default 1.0x (0.2*5)
        didSet { currentRateIndex = max(0, min(currentRateIndex, allowedRates.count - 1)) }
    }

    private enum PlaybackDirection { case forward, backward }
    private var playbackDirection: PlaybackDirection = .forward
    private var isRepeatEnabled: Bool = false
    private var isPingPongEnabled: Bool = false
    private var rotationQuarterTurns: Int = 0

    private var controlsContainer: HUDContainerView?
    private var trackingArea: NSTrackingArea?
    private var aButton: ModernHUDButton?
    private var bButton: ModernHUDButton?
    private var clearButton: ModernHUDButton?
    private var repeatButton: ModernHUDButton?
    private var reverseButton: ModernHUDButton?

    private var eventMonitor: Any?
    private var scrollMonitor: Any?
    private var mouseMonitor: Any?
    private var lastMouseLocation: NSPoint = .zero
    private var isScrollSeeking: Bool = false
    private var wasPlayingBeforeScroll: Bool = false
    private var targetScrollTime: CMTime = .zero
    private var lastSeekTimestamp: Date = .distantPast
    private var scrollEndTimer: Timer?
    private var hideControlsWorkItem: DispatchWorkItem?
    private let controlsHideDelay: TimeInterval = 0.5

    override func loadView() {
        let dropView = FileDropView()
        view = dropView
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor

        playerView.player = player
        playerView.controlsStyle = .floating // overlay UI that appears on hover
        playerView.showsFullScreenToggleButton = true
        playerView.showsFrameSteppingButtons = true
        playerView.showsSharingServiceButton = false
        playerView.translatesAutoresizingMaskIntoConstraints = false

        // Wire file-drop callback to open URL
        dropView.onOpenURL = { [weak self] url in
            self?.open(url: url)
        }

        view.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: view.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // Initial tracking area setup
        addTrackingArea()

        // Handle key events locally, but only if this window is key
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, let window = self.view.window, window.isKeyWindow else { return event }
            if self.handleKey(event: event) { return nil }
            return event
        }

        // Handle scroll wheel / trackpad gestures locally for smooth seeking
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self = self, let window = self.view.window, window.isKeyWindow else { return event }
            self.handleUserActivity()
            if self.handleScrollWheel(event: event) { return nil }
            return event
        }

        // Handle mouse movement / clicks to reveal overlay controls
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, let window = self.view.window, window.isKeyWindow else { return event }
            if event.type == .mouseMoved {
                self.handleMouseMoved(event: event)
            } else {
                self.handleUserActivity()
            }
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
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        scrollEndTimer?.invalidate()
        hideControlsWorkItem?.cancel()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        addTrackingArea()
        setupOverlayControls()
    }

    func promptOpenFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            .movie, .mpeg4Movie, .quickTimeMovie, .video,
            .audio, .mp3, .wav, .aiff, .mpeg4Audio
        ]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Open Media"

        let response = panel.runModal()
        if response == .OK, let url = panel.url {
            open(url: url)
        }
    }

    func open(url: URL) {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral // preserve pitch when rate changes across a wider range
        player.replaceCurrentItem(with: item)
        playbackDirection = .forward
        setRateIndex(currentRateIndex)
        player.play()

        // Update window title and represented URL
        view.window?.title = url.lastPathComponent
        view.window?.representedURL = url

        // Configure display (video vs audio) and resize window
        configureMediaDisplay(for: item, url: url)

        // Reset rotation when opening new media
        rotationQuarterTurns = 0
        applyRotationTransform()

        // Reset AB repeat for new media
        repeatStart = nil
        repeatEnd = nil
        updateABButtons()
        updateRepeatReverseButtons()
        showControls()

        // Observe end-of-item to enforce looping at boundaries
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.handleItemDidReachEnd()
        }

        // Install boundary observers for AB or whole repeat
        installBoundaryObserversForCurrentLoopRange()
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
        // Only loop when Repeat or Reverse is enabled
        guard isRepeatEnabled || isPingPongEnabled else { return nil }
        guard let item = player.currentItem else { return nil }

        // Priority 1: A-B Repeat (if both points are set and valid)
        if let a = repeatStart, let b = repeatEnd, CMTimeCompare(b, a) > 0 {
            return (a, b)
        }
        
        // Priority 2: Whole video Repeat
        let duration = item.duration
        if duration.isNumeric && duration.seconds > 0 {
            return (CMTime.zero, duration)
        }
        
        return nil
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
                    let target = CMTimeSubtract(b, epsilon)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    player.rate = -allowedRates[currentRateIndex]
                }
            case .backward:
                if current <= CMTimeAdd(a, epsilon) {
                    playbackDirection = .forward
                    let target = CMTimeAdd(a, epsilon)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    player.rate = allowedRates[currentRateIndex]
                }
            }
        } else {
            // Forward-only loop
            // Jump if we passed the end point OR if we are significantly before the start point (when AB is set)
            let isABSet = (repeatStart != nil && repeatEnd != nil)
            let hasPassedEnd = (current >= CMTimeSubtract(b, epsilon))
            let isBeforeStart = isABSet && (current < CMTimeSubtract(a, epsilon))

            if hasPassedEnd || isBeforeStart {
                player.seek(to: a, toleranceBefore: .zero, toleranceAfter: .zero)
                if player.rate <= 0 {
                    playbackDirection = .forward
                    player.rate = allowedRates[currentRateIndex]
                }
            }
        }
    }

    private func handleItemDidReachEnd() {
        guard let range = currentLoopRange() else { return }
        let a = range.start
        let b = range.end
        let epsilon = CMTime(seconds: 0.02, preferredTimescale: 600)

        if isPingPongEnabled {
            playbackDirection = .backward
            let target = CMTimeSubtract(b, epsilon)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self else { return }
                let base = self.allowedRates[self.currentRateIndex]
                self.player.rate = -abs(base)
            }
        } else {
            let target = CMTimeAdd(a, epsilon)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self else { return }
                self.playbackDirection = .forward
                let base = self.allowedRates[self.currentRateIndex]
                self.player.rate = abs(base)
            }
        }
    }

    private func handleScrollWheel(event: NSEvent) -> Bool {
        guard let item = player.currentItem else { return false }

        let deltaX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX * 10
        let deltaY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 10

        // スクロール中（isScrollSeeking）でない場合は開始条件をゆるやかにチェック
        if !isScrollSeeking {
            guard abs(deltaX) > abs(deltaY), abs(deltaX) > 0.05 else { return false }
        } else {
            // 既にスクロール中の場合、縦移動メインでない限り（斜めや超低速な「ズルズル」移動も含め）受け入れる
            guard abs(deltaX) * 2.0 >= abs(deltaY) || abs(deltaX) > 0.01 else { return false }
        }

        let duration = item.duration
        guard duration.isNumeric && duration.seconds > 0 else { return false }

        if !isScrollSeeking {
            isScrollSeeking = true
            wasPlayingBeforeScroll = (player.rate != 0)
            player.pause()
            targetScrollTime = player.currentTime()
        }

        // ピクセルあたりの移動秒数（左右スクロールによるシーク感度）
        let secondsPerPixel: Double = 0.05
        let deltaSeconds = Double(deltaX) * secondsPerPixel

        if abs(deltaSeconds) > 0.0001 {
            let newSeconds = max(0, min(duration.seconds, targetScrollTime.seconds + deltaSeconds))
            targetScrollTime = CMTime(seconds: newSeconds, preferredTimescale: 600)
            performSmoothSeek(to: targetScrollTime)
        }

        // スクロール停止検知用タイマー（ゆっくり動かしている最中にタイムアウトしないよう 0.4秒に設定）
        scrollEndTimer?.invalidate()
        scrollEndTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.finishScrollSeeking()
        }

        if event.phase == .ended || event.phase == .cancelled || (event.phase == [] && event.momentumPhase == .ended) {
            finishScrollSeeking()
        }

        return true
    }

    private func performSmoothSeek(to targetTime: CMTime) {
        showHUD(text: timeString(from: targetTime))

        let now = Date()
        // 直近のseekから0.03秒（約30fps）未満の場合は適度に間引く
        guard now.timeIntervalSince(lastSeekTimestamp) >= 0.03 else { return }
        lastSeekTimestamp = now

        let tolerance = CMTime(seconds: 0.08, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    private func finishScrollSeeking() {
        scrollEndTimer?.invalidate()
        scrollEndTimer = nil

        guard isScrollSeeking else { return }
        isScrollSeeking = false

        let finalTime = targetScrollTime
        player.seek(to: finalTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self = self else { return }
            if self.wasPlayingBeforeScroll {
                self.setRateIndex(self.currentRateIndex)
            }
        }
    }

    private func handleKey(event: NSEvent) -> Bool {
        // Ctrl+Q to quit
        if event.modifierFlags.contains(.control),
           let chars = event.charactersIgnoringModifiers?.lowercased(), chars == "q" {
            NSApp.terminate(nil)
            return true
        }

        // Cmd+Q to quit (in case there's no menu handling)
        if event.modifierFlags.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased(), chars == "q" {
            NSApp.terminate(nil)
            return true
        }

        // Arrow key seeking
        switch event.keyCode {
        case 123: // left
            seek(by: event.modifierFlags.contains(.shift) ? -30 : -5)
            return true
        case 124: // right
            seek(by: event.modifierFlags.contains(.shift) ? 30 : 5)
            return true
        default:
            break
        }

        // Allow Option/Shift so JIS keyboards can input '[' and ']' (Option+8/9)
        if event.modifierFlags.contains(.command) {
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
        case "r":
            rotate90()
            return true
        case "f":
            view.window?.toggleFullScreen(nil)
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
        updateABButtons()
        showControls()
        installBoundaryObserversForCurrentLoopRange()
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
        
        // Auto-enable repeat when B is set
        isRepeatEnabled = true
        updateRepeatReverseButtons()
        updateABButtons()
        showControls()
        
        installBoundaryObserversForCurrentLoopRange()
    }

    private func clearRepeat() {
        repeatStart = nil
        repeatEnd = nil
        showHUD(text: "AB cleared")
        updateABButtons()
        showControls()
        installBoundaryObserversForCurrentLoopRange()
    }

    func stopPlaybackAndClear() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func seek(by deltaSeconds: Double) {
        guard let item = player.currentItem else { return }
        let current = item.currentTime()
        let target = CMTime(seconds: max(0, current.seconds + deltaSeconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func rotate90() {
        guard let item = player.currentItem, !item.asset.tracks(withMediaType: .video).isEmpty else {
            showHUD(text: "Rotation N/A (Audio)")
            return
        }
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4
        applyRotationTransform()
        showHUD(text: "Rotate \(rotationQuarterTurns * 90)°")
    }

    private func applyRotationTransform() {
        guard let item = player.currentItem,
              let track = item.asset.tracks(withMediaType: .video).first else {
            // No item yet; nothing to rotate
            player.currentItem?.videoComposition = nil
            return
        }

        // Compute displayed size after the asset's preferredTransform
        let natural = track.naturalSize
        let displayed = natural.applying(track.preferredTransform)
        let w = abs(displayed.width)
        let h = abs(displayed.height)

        let composition = AVMutableVideoComposition()
        composition.frameDuration = CMTime(value: 1, timescale: 30)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: item.asset.duration)

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)

        var transform = track.preferredTransform
        switch rotationQuarterTurns {
        case 1: // 90°
            transform = transform.translatedBy(x: h, y: 0).rotated(by: .pi / 2)
            composition.renderSize = CGSize(width: h, height: w)
        case 2: // 180°
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi)
            composition.renderSize = CGSize(width: w, height: h)
        case 3: // 270°
            transform = transform.translatedBy(x: 0, y: w).rotated(by: 3 * .pi / 2)
            composition.renderSize = CGSize(width: h, height: w)
        default:
            composition.renderSize = CGSize(width: w, height: h)
        }

        layerInstruction.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layerInstruction]
        composition.instructions = [instruction]

        if rotationQuarterTurns == 0 {
            item.videoComposition = nil
        } else {
            item.videoComposition = composition
        }
    }

    private func configureMediaDisplay(for item: AVPlayerItem, url: URL) {
        let asset = item.asset
        asset.loadValuesAsynchronously(forKeys: ["tracks", "commonMetadata"]) { [weak self] in
            guard let self = self else { return }
            var hasVideo = false
            var natural = CGSize(width: 960, height: 540)
            var error: NSError?
            let status = asset.statusOfValue(forKey: "tracks", error: &error)
            if status == .loaded {
                if let track = asset.tracks(withMediaType: .video).first {
                    hasVideo = true
                    let transformed = track.naturalSize.applying(track.preferredTransform)
                    natural = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                }
            }

            let metadata = self.extractAudioMetadata(from: asset, fallbackURL: url)

            DispatchQueue.main.async {
                guard let window = self.view.window else { return }
                window.title = url.lastPathComponent
                window.representedURL = url

                if hasVideo {
                    self.audioDisplayView?.isHidden = true
                    self.resizeWindow(to: natural)
                } else {
                    self.ensureAudioDisplayView()
                    self.audioDisplayView?.configure(title: metadata.title, artist: metadata.artist, artwork: metadata.artwork)
                    self.audioDisplayView?.isHidden = false
                    self.resizeWindow(to: CGSize(width: 520, height: 360))
                }
            }
        }
    }

    private func extractAudioMetadata(from asset: AVAsset, fallbackURL: URL) -> (title: String, artist: String, artwork: NSImage?) {
        var title: String?
        var artist: String?
        var artwork: NSImage?

        for item in asset.commonMetadata {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle:
                title = item.stringValue
            case .commonKeyArtist:
                artist = item.stringValue
            case .commonKeyArtwork:
                if let data = item.dataValue {
                    artwork = NSImage(data: data)
                }
            default:
                break
            }
        }

        let resolvedTitle: String
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            resolvedTitle = t
        } else {
            resolvedTitle = fallbackURL.deletingPathExtension().lastPathComponent
        }

        let ext = fallbackURL.pathExtension.uppercased()
        let defaultSubtitle = ext.isEmpty ? "Audio File" : "\(ext) Audio"
        let resolvedArtist: String
        if let a = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            resolvedArtist = a
        } else {
            resolvedArtist = defaultSubtitle
        }

        return (resolvedTitle, resolvedArtist, artwork)
    }

    private func ensureAudioDisplayView() {
        if audioDisplayView != nil { return }
        guard let overlay = playerView.contentOverlayView else { return }
        let audioView = AudioDisplayView()
        audioView.translatesAutoresizingMaskIntoConstraints = false
        if let controls = controlsContainer {
            overlay.addSubview(audioView, positioned: .below, relativeTo: controls)
        } else {
            overlay.addSubview(audioView)
        }
        NSLayoutConstraint.activate([
            audioView.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            audioView.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            audioView.topAnchor.constraint(equalTo: overlay.topAnchor),
            audioView.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
        ])
        self.audioDisplayView = audioView
    }

    private func resizeWindow(to natural: CGSize) {
        guard let window = self.view.window else { return }
        let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1680, height: 1050)
        let maxSize = CGSize(width: visible.width * 0.9, height: visible.height * 0.9)
        let scale = min(1.0, min(maxSize.width / natural.width, maxSize.height / natural.height))
        let finalSize = CGSize(width: max(320, natural.width * scale), height: max(180, natural.height * scale))
        window.setContentSize(finalSize)
        window.center()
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

    // MARK: - Overlay controls
    private func setupOverlayControls() {
        if controlsContainer != nil { return } // Already setup
        guard let overlay = playerView.contentOverlayView else { return }

        let container = HUDContainerView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.alphaValue = 0.0
        container.isHidden = true
        overlay.addSubview(container)

        NSLayoutConstraint.activate([
            container.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            container.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -24)
        ])

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -7)
        ])

        let aBtn = ModernHUDButton(title: "A", target: self, action: #selector(didTapA), style: .normal)
        aBtn.toolTip = "A地点を設定（現在位置 / キー: [ ）"

        let bBtn = ModernHUDButton(title: "B", target: self, action: #selector(didTapB), style: .normal)
        bBtn.toolTip = "B地点を設定（現在位置 / キー: ] ）"

        let clrBtn = ModernHUDButton(title: "Clear AB", target: self, action: #selector(didTapClearAB), style: .normal)
        clrBtn.toolTip = "A-B区間を解除（キー: / ）"

        let separator = NSView()
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.22).cgColor
        separator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            separator.widthAnchor.constraint(equalToConstant: 1),
            separator.heightAnchor.constraint(equalToConstant: 18)
        ])

        let rptBtn = ModernHUDButton(
            title: "Repeat OFF",
            target: self,
            action: #selector(didToggleRepeat),
            style: .toggle(activeColor: NSColor(red: 0.08, green: 0.48, blue: 0.98, alpha: 0.95))
        )
        rptBtn.toolTip = "リピート再生のON/OFF"

        let revBtn = ModernHUDButton(
            title: "Reverse OFF",
            target: self,
            action: #selector(didToggleReverse),
            style: .toggle(activeColor: NSColor(red: 0.62, green: 0.30, blue: 0.88, alpha: 0.95))
        )
        revBtn.toolTip = "端で反転（ピンポン再生）のON/OFF"

        [aBtn, bBtn, clrBtn, separator, rptBtn, revBtn].forEach { stack.addArrangedSubview($0) }

        controlsContainer = container
        aButton = aBtn
        bButton = bBtn
        clearButton = clrBtn
        repeatButton = rptBtn
        reverseButton = revBtn

        updateABButtons()
        updateRepeatReverseButtons()
    }

    private func addTrackingArea() {
        trackingArea.map { view.removeTrackingArea($0) }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect]
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        view.addTrackingArea(area)
        trackingArea = area
    }

    private func handleMouseMoved(event: NSEvent) {
        let loc = event.locationInWindow
        // マウスが実際に0.5px以上動いた場合のみ検知（静止中の偽イベント防止）
        guard abs(loc.x - lastMouseLocation.x) > 0.5 || abs(loc.y - lastMouseLocation.y) > 0.5 else { return }
        lastMouseLocation = loc
        handleUserActivity()
    }

    private func handleUserActivity() {
        showControls()
    }

    override func mouseEntered(with event: NSEvent) {
        handleMouseMoved(event: event)
    }

    override func mouseMoved(with event: NSEvent) {
        handleMouseMoved(event: event)
    }

    override func mouseExited(with event: NSEvent) {
        scheduleHideControls(delay: 0.1)
    }

    private func showControls() {
        if controlsContainer == nil {
            setupOverlayControls()
        }
        guard let container = controlsContainer else { return }

        hideControlsWorkItem?.cancel()
        hideControlsWorkItem = nil

        if container.isHidden || container.alphaValue < 1.0 {
            container.isHidden = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                container.animator().alphaValue = 1.0
            }
        }

        scheduleHideControls()
    }

    private func scheduleHideControls(delay: TimeInterval? = nil) {
        hideControlsWorkItem?.cancel()

        let timeout = delay ?? controlsHideDelay
        let work = DispatchWorkItem { [weak self] in
            self?.hideControls()
        }
        hideControlsWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func hideControls() {
        hideControlsWorkItem?.cancel()
        hideControlsWorkItem = nil
        guard let container = controlsContainer, !container.isHidden else { return }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            container.animator().alphaValue = 0.0
        }, completionHandler: { [weak container] in
            if let container = container, container.alphaValue == 0.0 {
                container.isHidden = true
            }
        })
    }

    @objc private func didTapA() { setRepeatStart() }
    @objc private func didTapB() { setRepeatEnd() }
    @objc private func didTapClearAB() { clearRepeat() }
    @objc private func didToggleRepeat(_ sender: NSButton) {
        isRepeatEnabled.toggle()
        updateRepeatReverseButtons()
        showHUD(text: isRepeatEnabled ? "Repeat ON" : "Repeat OFF")
        showControls()
        installBoundaryObserversForCurrentLoopRange()
    }
    @objc private func didToggleReverse(_ sender: NSButton) {
        isPingPongEnabled.toggle()
        updateRepeatReverseButtons()
        showHUD(text: isPingPongEnabled ? "Reverse ON" : "Reverse OFF")
        showControls()
        installBoundaryObserversForCurrentLoopRange()
    }

    private func updateABButtons() {
        if let a = repeatStart {
            aButton?.title = "A: " + timeString(from: a)
            aButton?.isActive = true
        } else {
            aButton?.title = "A"
            aButton?.isActive = false
        }

        if let b = repeatEnd {
            bButton?.title = "B: " + timeString(from: b)
            bButton?.isActive = true
        } else {
            bButton?.title = "B"
            bButton?.isActive = false
        }

        let hasAB = (repeatStart != nil || repeatEnd != nil)
        clearButton?.alphaValue = hasAB ? 1.0 : 0.5
        aButton?.updateAppearance()
        bButton?.updateAppearance()
        clearButton?.updateAppearance()
    }

    private func updateRepeatReverseButtons() {
        repeatButton?.isActive = isRepeatEnabled
        repeatButton?.title = isRepeatEnabled ? "Repeat ON" : "Repeat OFF"
        repeatButton?.updateAppearance()

        reverseButton?.isActive = isPingPongEnabled
        reverseButton?.title = isPingPongEnabled ? "Reverse ON" : "Reverse OFF"
        reverseButton?.updateAppearance()
    }

    private func installBoundaryObserversForCurrentLoopRange() {
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        guard let range = currentLoopRange() else { boundaryObserver = nil; return }
        let epsilon = CMTime(seconds: 0.02, preferredTimescale: 600)
        var times: [NSValue] = []
        if isPingPongEnabled {
            times = [NSValue(time: CMTimeAdd(range.start, epsilon)), NSValue(time: CMTimeSubtract(range.end, epsilon))]
        } else {
            times = [NSValue(time: CMTimeSubtract(range.end, epsilon))]
        }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: times, queue: .main) { [weak self] in
            guard let self else { return }
            let current = self.player.currentTime()
            self.handleLooping(at: current)
        }
    }
}

// MARK: - Modern HUD Components

final class HUDContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 0.95).cgColor
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.22).cgColor
        layer?.borderWidth = 1.0

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.shadowBlurRadius = 12
        self.shadow = shadow
    }
}

final class ModernHUDButton: NSButton {
    enum Style {
        case normal
        case toggle(activeColor: NSColor)
    }

    var buttonStyle: Style = .normal {
        didSet { updateAppearance() }
    }

    var isActive: Bool = false {
        didSet { updateAppearance() }
    }

    private var isHovered: Bool = false {
        didSet { updateAppearance() }
    }

    private var trackingAreaRef: NSTrackingArea?

    init(title: String, target: AnyObject?, action: Selector?, style: Style = .normal) {
        super.init(frame: .zero)
        self.buttonStyle = style
        self.target = target
        self.action = action
        self.title = title
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    override var title: String {
        didSet { updateAppearance() }
    }

    private func commonInit() {
        isBordered = false
        wantsLayer = true
        alignment = .center
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: max(size.width + 20, 52), height: 28)
    }

    func updateAppearance() {
        let titleColor: NSColor = .white
        let font = NSFont.systemFont(ofSize: 12, weight: isActive ? .bold : .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrTitle = NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: titleColor,
                .font: font,
                .paragraphStyle: paragraph
            ]
        )
        attributedTitle = attrTitle

        switch buttonStyle {
        case .normal:
            if isActive {
                let emerald = NSColor(red: 0.15, green: 0.55, blue: 0.35, alpha: 0.95)
                if isHovered {
                    layer?.backgroundColor = emerald.blended(withFraction: 0.15, of: .white)?.cgColor ?? emerald.cgColor
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
                } else {
                    layer?.backgroundColor = emerald.cgColor
                    layer?.borderColor = NSColor(white: 1.0, alpha: 0.35).cgColor
                }
            } else {
                if isHovered {
                    layer?.backgroundColor = NSColor(red: 0.32, green: 0.34, blue: 0.38, alpha: 0.98).cgColor
                    layer?.borderColor = NSColor(white: 1.0, alpha: 0.45).cgColor
                } else {
                    layer?.backgroundColor = NSColor(red: 0.22, green: 0.23, blue: 0.26, alpha: 0.92).cgColor
                    layer?.borderColor = NSColor(white: 1.0, alpha: 0.22).cgColor
                }
            }

        case .toggle(let activeColor):
            if isActive {
                if isHovered {
                    layer?.backgroundColor = activeColor.blended(withFraction: 0.15, of: .white)?.cgColor ?? activeColor.cgColor
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
                } else {
                    layer?.backgroundColor = activeColor.cgColor
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
                }
            } else {
                if isHovered {
                    layer?.backgroundColor = NSColor(red: 0.32, green: 0.34, blue: 0.38, alpha: 0.98).cgColor
                    layer?.borderColor = NSColor(white: 1.0, alpha: 0.45).cgColor
                } else {
                    layer?.backgroundColor = NSColor(red: 0.22, green: 0.23, blue: 0.26, alpha: 0.92).cgColor
                    layer?.borderColor = NSColor(white: 1.0, alpha: 0.22).cgColor
                }
            }
        }
        invalidateIntrinsicContentSize()
    }
}

// MARK: - File drop view
final class FileDropView: NSView {
    var onOpenURL: ((URL) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        return canReadFileURL(from: sender) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let url = readFirstFileURL(from: sender) else { return false }
        onOpenURL?(url)
        return true
    }

    private func canReadFileURL(from draggingInfo: NSDraggingInfo) -> Bool {
        return readFirstFileURL(from: draggingInfo) != nil
    }

    private func readFirstFileURL(from draggingInfo: NSDraggingInfo) -> URL? {
        let pasteboard = draggingInfo.draggingPasteboard
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let str = item.string(forType: .fileURL), let url = URL(string: str) {
                    return url
                }
            }
        }
        if let urls = draggingInfo.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], let first = urls.first {
            return first
        }
        return nil
    }
}

// MARK: - Audio Display View
final class AudioDisplayView: NSView {
    private let artworkContainer = NSView()
    private let artworkImageView = NSImageView()
    private let symbolPlaceholderView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).cgColor

        let cardStack = NSStackView()
        cardStack.orientation = .vertical
        cardStack.alignment = .centerX
        cardStack.spacing = 14
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardStack)

        // Artwork container
        artworkContainer.translatesAutoresizingMaskIntoConstraints = false
        artworkContainer.wantsLayer = true
        artworkContainer.layer?.cornerRadius = 14
        artworkContainer.layer?.masksToBounds = true
        artworkContainer.layer?.borderColor = NSColor(white: 1.0, alpha: 0.15).cgColor
        artworkContainer.layer?.borderWidth = 1.0
        artworkContainer.layer?.backgroundColor = NSColor(red: 0.14, green: 0.16, blue: 0.20, alpha: 1.0).cgColor

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowBlurRadius = 12
        artworkContainer.shadow = shadow

        NSLayoutConstraint.activate([
            artworkContainer.widthAnchor.constraint(equalToConstant: 140),
            artworkContainer.heightAnchor.constraint(equalToConstant: 140)
        ])

        // Artwork image view
        artworkImageView.imageScaling = .scaleProportionallyUpOrDown
        artworkImageView.translatesAutoresizingMaskIntoConstraints = false
        artworkContainer.addSubview(artworkImageView)
        NSLayoutConstraint.activate([
            artworkImageView.leadingAnchor.constraint(equalTo: artworkContainer.leadingAnchor),
            artworkImageView.trailingAnchor.constraint(equalTo: artworkContainer.trailingAnchor),
            artworkImageView.topAnchor.constraint(equalTo: artworkContainer.topAnchor),
            artworkImageView.bottomAnchor.constraint(equalTo: artworkContainer.bottomAnchor)
        ])

        // Placeholder symbol view
        symbolPlaceholderView.translatesAutoresizingMaskIntoConstraints = false
        let symbolImageView = NSImageView()
        symbolImageView.translatesAutoresizingMaskIntoConstraints = false
        let config = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
        let symbolImage = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Audio")?.withSymbolConfiguration(config)
        symbolImageView.image = symbolImage
        symbolImageView.contentTintColor = NSColor(white: 0.75, alpha: 1.0)
        symbolPlaceholderView.addSubview(symbolImageView)
        NSLayoutConstraint.activate([
            symbolImageView.centerXAnchor.constraint(equalTo: symbolPlaceholderView.centerXAnchor),
            symbolImageView.centerYAnchor.constraint(equalTo: symbolPlaceholderView.centerYAnchor)
        ])
        artworkContainer.addSubview(symbolPlaceholderView)
        NSLayoutConstraint.activate([
            symbolPlaceholderView.leadingAnchor.constraint(equalTo: artworkContainer.leadingAnchor),
            symbolPlaceholderView.trailingAnchor.constraint(equalTo: artworkContainer.trailingAnchor),
            symbolPlaceholderView.topAnchor.constraint(equalTo: artworkContainer.topAnchor),
            symbolPlaceholderView.bottomAnchor.constraint(equalTo: artworkContainer.bottomAnchor)
        ])

        // Title label
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        // Artist / info label
        artistLabel.textColor = NSColor(white: 0.65, alpha: 1.0)
        artistLabel.font = .systemFont(ofSize: 13, weight: .medium)
        artistLabel.alignment = .center
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.maximumNumberOfLines = 1
        artistLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, artistLabel])
        textStack.orientation = .vertical
        textStack.alignment = .centerX
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false

        cardStack.addArrangedSubview(artworkContainer)
        cardStack.addArrangedSubview(textStack)

        NSLayoutConstraint.activate([
            cardStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            cardStack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -24),
            cardStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            cardStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            artistLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460)
        ])
    }

    func configure(title: String, artist: String, artwork: NSImage?) {
        titleLabel.stringValue = title
        artistLabel.stringValue = artist
        if let artwork = artwork {
            artworkImageView.image = artwork
            artworkImageView.isHidden = false
            symbolPlaceholderView.isHidden = true
        } else {
            artworkImageView.image = nil
            artworkImageView.isHidden = true
            symbolPlaceholderView.isHidden = false
        }
    }
}

// Explicit application entry point and run loop
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
