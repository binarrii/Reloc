import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Floating live guidance while switching system Location Services off and on.
@MainActor
final class LocationRefreshPresenter: NSObject, ObservableObject {
    static let shared = LocationRefreshPresenter()

    @Published private(set) var isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    /// Called when the PiP guide closes, fails to start, or tears down so view-model refresh flags never stick.
    var onGuideClosed: (() -> Void)?

    private var hostView: SampleBufferHostView?
    private var pipController: AVPictureInPictureController?
    private var possibleObserver: NSKeyValueObservation?
    private var dismissTimer: Timer?
    private var heartbeatTimer: Timer?
    private var transientAudioPlayer: AVAudioPlayer?
    private var postCloseAudioGraceTimer: Timer?
    private var isPostCloseAudioGraceActive = false

    private static let cachedSubAudibleWAVData: Data = makeSubAudibleLoopWAVData()

    private struct RenderCacheKey: Equatable {
        let outcome: Outcome
        let stepIndex: Int
        let headline: String
        let subtitle: String
        let countdownSeconds: Int?
        let languageCode: String
    }

    private static let sharedColorSpace = CGColorSpaceCreateDeviceRGB()

    private var stepIndex: Int = 1
    private var headline: String = L10n.tr("pip.preparing.headline")
    private var subtitle: String = L10n.tr("pip.preparing.subtitle")
    private var countdownSeconds: Int?
    private var outcome: Outcome = .inProgress
    private var frameCounter: Int64 = 0
    private var wantsAutoStart = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var cachedRenderKey: RenderCacheKey?
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedFormatDescription: CMVideoFormatDescription?

    enum Outcome: Equatable {
        case inProgress
        case succeeded
        case failed
    }

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    @discardableResult
    func startLocationRefreshGuide(countdownSeconds: Int = 7, isDistant: Bool = false) -> Bool {
        dismissTimer?.invalidate()
        dismissTimer = nil
        postCloseAudioGraceTimer?.invalidate()
        postCloseAudioGraceTimer = nil
        isPostCloseAudioGraceActive = false
        stopHeartbeat()

        let clampedSecs = max(5, min(30, countdownSeconds))
        self.stepIndex = 1
        self.headline = L10n.tr("pip.step1.headline")
        self.subtitle = isDistant
            ? L10n.format("pip.step1.distant_subtitle_seconds", clampedSecs)
            : L10n.format("pip.step1.subtitle_seconds", clampedSecs)
        self.countdownSeconds = nil
        self.outcome = .inProgress
        self.wantsAutoStart = true

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isSupported = false
            cleanupControllerResources(stopActivePiP: false, notifyGuideClosed: false, forceStopTransientAudio: true)
            return false
        }
        isSupported = true

        guard ensureControllerAttached() else {
            cleanupControllerResources(stopActivePiP: false, notifyGuideClosed: false, forceStopTransientAudio: true)
            return false
        }
        startTransientAudioKeepAlive()
        enqueueCurrentFrame()
        startHeartbeat()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.tryStartPiPIfDesired()
        }
        return true
    }

    private func startHeartbeat() {
        stopHeartbeat()
        // Periodic lightweight frame refresh keeps the PiP sample-buffer pipeline alive across
        // longer 18–30s distant cache flushes and Step 3 lock waits.
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.outcome == .inProgress, self.hostView != nil else { return }
                self.enqueueCurrentFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    func updateLocationRefresh(step: Int, headline: String, subtitle: String, countdown: Int? = nil) {
        if self.outcome == .inProgress,
           self.stepIndex == step,
           self.headline == headline,
           self.subtitle == subtitle,
           self.countdownSeconds == countdown {
            return
        }
        self.stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        self.countdownSeconds = countdown
        self.outcome = .inProgress
        enqueueCurrentFrame()
    }

    func finishLocationRefresh(succeeded: Bool, message: String, headline: String? = nil) {
        stopHeartbeat()
        postCloseAudioGraceTimer?.invalidate()
        postCloseAudioGraceTimer = nil
        isPostCloseAudioGraceActive = false
        stopTransientAudioPlayer()
        self.outcome = succeeded ? .succeeded : .failed
        self.stepIndex = succeeded ? 3 : self.stepIndex
        self.headline = headline ?? (succeeded ? L10n.tr("pip.finish.succeeded.headline") : L10n.tr("pip.finish.cancelled.headline"))
        self.subtitle = message
        self.countdownSeconds = nil
        self.wantsAutoStart = false
        enqueueCurrentFrame()

        dismissTimer?.invalidate()
        let dTimer = Timer(timeInterval: succeeded ? 3.5 : 2.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.teardown()
            }
        }
        RunLoop.main.add(dTimer, forMode: .common)
        dismissTimer = dTimer
    }

    func togglePiP() {
        guard let pip = pipController else {
            guard ensureControllerAttached() else { return }
            if outcome == .inProgress {
                startTransientAudioKeepAlive()
            }
            enqueueCurrentFrame()
            wantsAutoStart = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.tryStartPiPIfDesired()
            }
            return
        }
        if pip.isPictureInPictureActive {
            wantsAutoStart = false
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            if outcome == .inProgress {
                startTransientAudioKeepAlive()
            }
            pip.startPictureInPicture()
        } else {
            if outcome == .inProgress {
                startTransientAudioKeepAlive()
            }
            wantsAutoStart = true
            enqueueCurrentFrame()
        }
    }

    /// Extends the transient sub-audible keep-alive window briefly after PiP closes while
    /// background lock acquisition finishes, then automatically stops audio and releases `AVAudioSession`.
    func extendPostCloseAudioGrace(seconds: TimeInterval = 15.0) {
        let clamped = max(1.0, min(30.0, seconds))
        postCloseAudioGraceTimer?.invalidate()
        isPostCloseAudioGraceActive = true
        startTransientAudioKeepAlive()
        let timer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.stopTransientAudioKeepAlive()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        postCloseAudioGraceTimer = timer
    }

    /// Immediately stops the transient sub-audible keep-alive player and cancels any post-close grace window.
    /// Deactivates `AVAudioSession` right away when no PiP card is currently on screen.
    func stopTransientAudioKeepAlive() {
        postCloseAudioGraceTimer?.invalidate()
        postCloseAudioGraceTimer = nil
        isPostCloseAudioGraceActive = false
        stopTransientAudioPlayer()
        if pipController == nil && !isActive && !wantsAutoStart {
            deactivateAudioSession()
        }
    }

    func teardown() {
        cleanupControllerResources(stopActivePiP: true, notifyGuideClosed: false, forceStopTransientAudio: true)
    }

    /// Tears down an inactive PiP controller/host view (e.g., if PiP never became active before
    /// returning to foreground) while preserving normal `onGuideClosed` -> post-close grace ordering.
    func dismissInactiveGuide() {
        guard !isActive else { return }
        cleanupControllerResources(stopActivePiP: false, notifyGuideClosed: true, forceStopTransientAudio: false)
    }

    private func cleanupControllerResources(
        stopActivePiP: Bool,
        notifyGuideClosed: Bool = false,
        forceStopTransientAudio: Bool = false
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopHeartbeat()
        wantsAutoStart = false

        if let pip = pipController {
            pip.delegate = nil
            if stopActivePiP && pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            }
        }
        possibleObserver?.invalidate()
        possibleObserver = nil
        pipController = nil
        hostView?.removeFromSuperview()
        hostView = nil
        pixelBufferPool = nil
        cachedRenderKey = nil
        cachedPixelBuffer = nil
        cachedFormatDescription = nil
        isActive = false
        isPossible = false

        if forceStopTransientAudio {
            postCloseAudioGraceTimer?.invalidate()
            postCloseAudioGraceTimer = nil
            isPostCloseAudioGraceActive = false
        }

        if notifyGuideClosed {
            onGuideClosed?()
        }

        if !isPostCloseAudioGraceActive {
            stopTransientAudioPlayer()
            deactivateAudioSession()
        }
    }

    // MARK: - Setup & Frame Rendering

    /// Synthesizes a 1-second 8 kHz mono 16-bit PCM WAV containing a ±1 LSB 20 Hz wave (~-90 dBFS).
    /// Played at `volume = 0.01` (-40 dB) -> ~-130 dBFS (inaudible, mixed with others) strictly while
    /// the PiP refresh guide or its bounded post-close lock grace window is active.
    static func makeSubAudibleLoopWAVData() -> Data {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = Int(sampleRate)
        let bytesPerSample = Int(bitsPerSample / 8)
        let dataSize = UInt32(sampleCount * Int(channels) * bytesPerSample)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bytesPerSample)
        let blockAlign = channels * UInt16(bytesPerSample)
        let riffChunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        var le32 = riffChunkSize.littleEndian
        withUnsafeBytes(of: &le32) { data.append(contentsOf: $0) }
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        le32 = UInt32(16).littleEndian
        withUnsafeBytes(of: &le32) { data.append(contentsOf: $0) }
        var le16 = UInt16(1).littleEndian // PCM
        withUnsafeBytes(of: &le16) { data.append(contentsOf: $0) }
        le16 = channels.littleEndian
        withUnsafeBytes(of: &le16) { data.append(contentsOf: $0) }
        le32 = sampleRate.littleEndian
        withUnsafeBytes(of: &le32) { data.append(contentsOf: $0) }
        le32 = byteRate.littleEndian
        withUnsafeBytes(of: &le32) { data.append(contentsOf: $0) }
        le16 = blockAlign.littleEndian
        withUnsafeBytes(of: &le16) { data.append(contentsOf: $0) }
        le16 = bitsPerSample.littleEndian
        withUnsafeBytes(of: &le16) { data.append(contentsOf: $0) }
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        le32 = dataSize.littleEndian
        withUnsafeBytes(of: &le32) { data.append(contentsOf: $0) }

        let frequency = 20.0
        for idx in 0..<sampleCount {
            let phase = 2.0 * Double.pi * frequency * (Double(idx) + 0.5) / Double(sampleRate)
            let sample: Int16 = sin(phase) >= 0 ? 1 : -1
            var leSample = sample.littleEndian
            withUnsafeBytes(of: &leSample) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func startTransientAudioKeepAlive() {
        configureAudioSession()
        if transientAudioPlayer == nil {
            if let player = try? AVAudioPlayer(data: Self.cachedSubAudibleWAVData, fileTypeHint: AVFileType.wav.rawValue) {
                player.numberOfLoops = -1
                player.volume = 0.01
                player.prepareToPlay()
                transientAudioPlayer = player
            }
        }
        if transientAudioPlayer?.isPlaying != true {
            transientAudioPlayer?.play()
        }
    }

    private func stopTransientAudioPlayer() {
        transientAudioPlayer?.stop()
        transientAudioPlayer = nil
    }

    @objc nonisolated private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType),
              type == .ended else {
            return
        }
        Task { @MainActor in
            guard (self.outcome == .inProgress && (self.isActive || self.wantsAutoStart))
                || self.isPostCloseAudioGraceActive else {
                return
            }
            self.startTransientAudioKeepAlive()
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @discardableResult
    private func ensureControllerAttached() -> Bool {
        guard let window = Self.activeKeyWindow() else { return false }

        if hostView == nil {
            let view = SampleBufferHostView(frame: CGRect(x: 16, y: 120, width: 320, height: 112))
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.alpha = 0.02 // Must stay non-zero & attached in window hierarchy for PiP eligibility
            window.addSubview(view)
            hostView = view
        } else if hostView?.superview == nil {
            window.addSubview(hostView!)
        }

        guard let displayLayer = hostView?.displayLayer else { return false }
        displayLayer.videoGravity = .resizeAspect

        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.requiresLinearPlayback = true
            possibleObserver = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor in
                    guard let self, self.pipController === ctrl else { return }
                    self.isPossible = possible
                    if possible {
                        self.tryStartPiPIfDesired()
                    }
                }
            }
            pipController = controller
        }
        return true
    }

    private func tryStartPiPIfDesired() {
        guard wantsAutoStart, let pip = pipController else { return }
        if !pip.isPictureInPictureActive && pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    private func enqueueCurrentFrame() {
        guard let displayLayer = hostView?.displayLayer else { return }
        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            guard let buffer = renderSampleBuffer() else { return }
            renderer.enqueue(buffer)
        } else {
            if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
                displayLayer.flush()
            }
            guard let buffer = renderSampleBuffer() else { return }
            displayLayer.enqueue(buffer)
        }
    }

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelBufferPool {
            return pixelBufferPool
        }
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let bufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess else { return nil }
        pixelBufferPool = pool
        return pool
    }

    private func renderSampleBuffer() -> CMSampleBuffer? {
        let width = 640
        let height = 224

        let renderKey = RenderCacheKey(
            outcome: outcome,
            stepIndex: stepIndex,
            headline: headline,
            subtitle: subtitle,
            countdownSeconds: countdownSeconds,
            languageCode: L10n.resolvedLanguageCode
        )

        let pb: CVPixelBuffer
        let format: CMVideoFormatDescription

        if renderKey == cachedRenderKey,
           let existingPB = cachedPixelBuffer,
           let existingFormat = cachedFormatDescription {
            pb = existingPB
            format = existingFormat
        } else {
            var pixelBuffer: CVPixelBuffer?
            let status: CVReturn
            if let pool = ensurePixelBufferPool(width: width, height: height) {
                status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            } else {
                let attrs: [CFString: Any] = [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                    kCVPixelBufferIOSurfacePropertiesKey: [:],
                ]
                status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    attrs as CFDictionary,
                    &pixelBuffer
                )
            }
            guard status == kCVReturnSuccess, let newPB = pixelBuffer else { return nil }

            CVPixelBufferLockBaseAddress(newPB, [])
            let drewSuccessfully: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(newPB, []) }
                guard let base = CVPixelBufferGetBaseAddress(newPB) else { return false }
                let bytesPerRow = CVPixelBufferGetBytesPerRow(newPB)
                let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

                guard let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sharedColorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }

                // Flip coordinates so UIKit/NSString drawing is upright
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1.0, y: -1.0)

                UIGraphicsPushContext(ctx)
                drawCard(in: CGRect(x: 0, y: 0, width: width, height: height))
                UIGraphicsPopContext()
                return true
            }()
            guard drewSuccessfully else { return nil }

            var formatDesc: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: newPB,
                formatDescriptionOut: &formatDesc
            ) == noErr, let newFormat = formatDesc else { return nil }

            cachedRenderKey = renderKey
            cachedPixelBuffer = newPB
            cachedFormatDescription = newFormat
            pb = newPB
            format = newFormat
        }

        frameCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }
        return sb
    }

    private func drawCard(in rect: CGRect) {
        // Dark sleek surface gradient
        let bgColors: [CGColor]
        switch outcome {
        case .inProgress:
            bgColors = [
                UIColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 1).cgColor,
            ]
        case .succeeded:
            bgColors = [
                UIColor(red: 0.05, green: 0.22, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.13, blue: 0.10, alpha: 1).cgColor,
            ]
        case .failed:
            bgColors = [
                UIColor(red: 0.24, green: 0.08, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.14, green: 0.05, blue: 0.06, alpha: 1).cgColor,
            ]
        }

        if let ctx = UIGraphicsGetCurrentContext(),
           let grad = CGGradient(colorsSpace: Self.sharedColorSpace, colors: bgColors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        }

        // Top accent bar
        let accentColor: UIColor
        switch outcome {
        case .inProgress:
            accentColor = UIColor(red: 0.30, green: 0.56, blue: 1.0, alpha: 1)
        case .succeeded:
            accentColor = UIColor(red: 0.16, green: 0.82, blue: 0.54, alpha: 1)
        case .failed:
            accentColor = UIColor(red: 0.96, green: 0.34, blue: 0.34, alpha: 1)
        }
        accentColor.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: rect.width, height: 6))

        let isRTL = L10n.isRTL
        let writingDirection: NSWritingDirection = isRTL ? .rightToLeft : .leftToRight

        // Header badge
        let dotRect = CGRect(x: isRTL ? rect.width - 36 : 24, y: 26, width: 12, height: 12)
        UIBezierPath(ovalIn: dotRect).fill()

        let headerPara = NSMutableParagraphStyle()
        headerPara.alignment = isRTL ? .right : .left
        headerPara.baseWritingDirection = writingDirection
        headerPara.lineBreakMode = .byTruncatingTail

        let headerText = L10n.tr("pip.header") as NSString
        headerText.draw(
            in: CGRect(x: isRTL ? 24 : 46, y: 20, width: rect.width - 70, height: 32),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 21, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.88),
                .paragraphStyle: headerPara,
            ]
        )

        // Trailing countdown or step pill
        if outcome == .inProgress {
            let statusBadge = L10n.format("pip.step_badge", stepIndex) as NSString
            let badgePara = NSMutableParagraphStyle()
            badgePara.alignment = isRTL ? .left : .right
            badgePara.baseWritingDirection = writingDirection
            statusBadge.draw(
                in: CGRect(x: 24, y: 22, width: rect.width - 48, height: 30),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: accentColor,
                    .paragraphStyle: badgePara,
                ]
            )
        }

        // Subtle divider
        UIColor.white.withAlphaComponent(0.12).setFill()
        UIRectFill(CGRect(x: 24, y: 58, width: rect.width - 48, height: 1.5))

        if let secs = countdownSeconds {
            let text = (secs > 0 ? L10n.format("pip.countdown.seconds", secs) : L10n.tr("pip.countdown.now")) as NSString
            let bigPara = NSMutableParagraphStyle()
            bigPara.alignment = .center
            bigPara.baseWritingDirection = writingDirection
            let bigAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: secs > 0 ? 68 : 44, weight: .bold),
                .foregroundColor: secs > 0
                    ? UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1)
                    : UIColor(red: 0.16, green: 0.86, blue: 0.56, alpha: 1),
                .paragraphStyle: bigPara,
            ]
            text.draw(
                in: CGRect(x: 24, y: secs > 0 ? 70 : 84, width: rect.width - 48, height: secs > 0 ? 86 : 64),
                withAttributes: bigAttrs
            )

            let hint = subtitle as NSString
            let hintPara = NSMutableParagraphStyle()
            hintPara.alignment = .center
            hintPara.lineBreakMode = .byWordWrapping
            hintPara.baseWritingDirection = writingDirection
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
                .paragraphStyle: hintPara,
            ]
            hint.draw(
                in: CGRect(x: 24, y: 158, width: rect.width - 48, height: 54),
                withAttributes: hintAttrs
            )
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = isRTL ? .right : .left
            paragraph.baseWritingDirection = writingDirection

            (headline as NSString).draw(
                in: CGRect(x: 24, y: 74, width: rect.width - 48, height: 46),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
            )

            let subPara = NSMutableParagraphStyle()
            subPara.lineSpacing = 4
            subPara.alignment = isRTL ? .right : .left
            subPara.baseWritingDirection = writingDirection
            (subtitle as NSString).draw(
                in: CGRect(x: 24, y: 124, width: rect.width - 48, height: 84),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.76),
                    .paragraphStyle: subPara,
                ]
            )
        }
    }

    private static func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first
    }
}

extension LocationRefreshPresenter: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.isActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.cleanupControllerResources(stopActivePiP: false, notifyGuideClosed: true)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.cleanupControllerResources(stopActivePiP: false, notifyGuideClosed: true)
        }
    }
}

extension LocationRefreshPresenter: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

private final class SampleBufferHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}
