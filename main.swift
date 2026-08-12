import Cocoa
import AVKit
import AVFoundation

final class PlayerViewController: NSViewController {
    private let player = AVPlayer()
    private let playerView = AVPlayerView()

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

    private var controlsContainer: NSView?
    private var trackingArea: NSTrackingArea?
    private var repeatButton: NSButton?
    private var reverseButton: NSButton?

    private var eventMonitor: Any?
    private var scrollMonitor: Any?
    private var isScrollSeeking: Bool = false
    private var wasPlayingBeforeScroll: Bool = false
    private var targetScrollTime: CMTime = .zero
    private var lastSeekTimestamp: Date = .distantPast
    private var scrollEndTimer: Timer?
    private var hideTimer: Timer?
    private let hideDelay: TimeInterval = 1.5 // Increased delay for better UX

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
            if self.handleScrollWheel(event: event) { return nil }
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
        scrollEndTimer?.invalidate()
        hideTimer?.invalidate()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        addTrackingArea()
        setupOverlayControls()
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

    func open(url: URL) {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral // preserve pitch when rate changes across a wider range
        player.replaceCurrentItem(with: item)
        playbackDirection = .forward
        setRateIndex(currentRateIndex)
        player.play()

        // Resize window to video's natural size
        resizeWindowToVideo(for: item.asset)

        // Reset rotation when opening new media
        rotationQuarterTurns = 0
        applyRotationTransform()

        // Reset AB repeat for new media
        repeatStart = nil
        repeatEnd = nil
        updateRepeatReverseButtons()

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
        
        installBoundaryObserversForCurrentLoopRange()
    }

    private func clearRepeat() {
        repeatStart = nil
        repeatEnd = nil
        showHUD(text: "AB cleared")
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

    // MARK: - Overlay controls
    private func setupOverlayControls() {
        if controlsContainer != nil { return } // Already setup
        guard let overlay = playerView.contentOverlayView else { return }

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        container.layer?.cornerRadius = 8
        container.alphaValue = 0.0
        overlay.addSubview(container)

        NSLayoutConstraint.activate([
            container.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            container.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -16)
        ])

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])

        func makeMomentary(title: String, action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            b.setButtonType(.momentaryPushIn)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }

        func makeToggle(title: String, action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            b.setButtonType(.pushOnPushOff)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }

        let aBtn = makeMomentary(title: "A", action: #selector(didTapA))
        aBtn.toolTip = "Set A"
        let bBtn = makeMomentary(title: "B", action: #selector(didTapB))
        bBtn.toolTip = "Set B"
        let clrBtn = makeMomentary(title: "AB Off", action: #selector(didTapClearAB))
        clrBtn.toolTip = "Clear A-B"
        let rptBtn = makeToggle(title: "Repeat OFF", action: #selector(didToggleRepeat))
        rptBtn.toolTip = "Toggle repeat"
        let revBtn = makeToggle(title: "Reverse OFF", action: #selector(didToggleReverse))
        revBtn.toolTip = "Toggle ping-pong (reverse at edges)"

        [aBtn, bBtn, clrBtn, rptBtn, revBtn].forEach { stack.addArrangedSubview($0) }

        controlsContainer = container
        repeatButton = rptBtn
        reverseButton = revBtn
    }

    private func addTrackingArea() {
        trackingArea.map { view.removeTrackingArea($0) }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect]
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        view.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        showControls()
    }

    override func mouseMoved(with event: NSEvent) {
        showControls()
    }

    override func mouseExited(with event: NSEvent) {
        // Optional: hide immediately on exit, or just let timer expire?
        // Let's hide immediately for a cleaner feel if leaving the window.
        // But if just leaving the tracking area (which is the whole view), yes hide.
        hideControls()
    }
    
    private func showControls() {
        if controlsContainer == nil {
            setupOverlayControls()
        }
        hideTimer?.invalidate()
        
        if controlsContainer?.alphaValue == 0.0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                controlsContainer?.animator().alphaValue = 1.0
            }
        }
        // Restart timer
        hideTimer = Timer.scheduledTimer(withTimeInterval: hideDelay, repeats: false) { [weak self] _ in
            self?.hideControls()
        }
    }
    
    private func hideControls() {
        hideTimer?.invalidate()
        hideTimer = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            controlsContainer?.animator().alphaValue = 0.0
        }
    }

    @objc private func didTapA() { setRepeatStart() }
    @objc private func didTapB() { setRepeatEnd() }
    @objc private func didTapClearAB() { clearRepeat() }
    @objc private func didToggleRepeat(_ sender: NSButton) {
        isRepeatEnabled.toggle()
        updateRepeatReverseButtons()
        showHUD(text: isRepeatEnabled ? "Repeat ON" : "Repeat OFF")
        installBoundaryObserversForCurrentLoopRange()
    }
    @objc private func didToggleReverse(_ sender: NSButton) {
        isPingPongEnabled.toggle()
        updateRepeatReverseButtons()
        showHUD(text: isPingPongEnabled ? "Reverse ON" : "Reverse OFF")
        installBoundaryObserversForCurrentLoopRange()
    }

    private func updateRepeatReverseButtons() {
        repeatButton?.state = isRepeatEnabled ? .on : .off
        reverseButton?.state = isPingPongEnabled ? .on : .off
        repeatButton?.title = isRepeatEnabled ? "Repeat ON" : "Repeat OFF"
        reverseButton?.title = isPingPongEnabled ? "Reverse ON" : "Reverse OFF"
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

// Explicit application entry point and run loop
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
