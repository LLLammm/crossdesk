import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuartzCore
import SwiftUI
import UIKit

/// Presents decoded NV12 frames through iOS's native video display path.
///
/// `AVSampleBufferDisplayLayer` handles YUV conversion and drawable scheduling
/// itself. This avoids the Core Image -> MTKView path, which can remain black
/// on a physical device even though VideoToolbox is producing valid frames.
struct NativeVideoView: UIViewRepresentable {
    @Environment(\.scenePhase) private var scenePhase

    /// Client-side display cap, separate from the capture frame rate that
    /// `RemoteVideoSettings` negotiates with the host over the wire. `0`
    /// leaves the display layer unthrottled so existing behaviour is kept.
    @AppStorage("remoteVideoDisplayFrameRateLimit") private var displayFrameRateLimit: Int = 0

    let pixelBuffer: CVPixelBuffer?
    let frameID: UInt64
    let captureUptime: TimeInterval
    /// Rate negotiated with the host, used to state the ProMotion intent.
    /// `0` leaves the panel on its default cadence.
    let preferredFrameRate: Int
    let onFrameSubmitted: (UInt64, TimeInterval) -> Void
    let pictureInPicture: RemotePictureInPicture

    /// The display cap is an upper bound on top of the negotiated rate; the
    /// display link must follow whichever is lower.
    private var effectiveFrameRate: Int {
        guard preferredFrameRate > 0 else { return 0 }
        guard displayFrameRateLimit > 0 else { return preferredFrameRate }
        return min(preferredFrameRate, displayFrameRateLimit)
    }

    func makeUIView(context: Context) -> SampleBufferVideoView {
        let view = SampleBufferVideoView(frame: .zero)
        view.frameRateLimit = displayFrameRateLimit
        view.preferredFrameRate = effectiveFrameRate
        pictureInPicture.attach(view)
        return view
    }

    func updateUIView(_ uiView: SampleBufferVideoView, context: Context) {
        // Background frames go straight from the RTC delegate to the display
        // layer: SwiftUI does not promise view updates while backgrounded.
        uiView.frameRateLimit = displayFrameRateLimit
        uiView.preferredFrameRate = effectiveFrameRate
        guard scenePhase != .background, !pictureInPicture.isPaused else { return }
        if uiView.display(pixelBuffer, isActive: true) {
            onFrameSubmitted(frameID, captureUptime)
        }
    }

    static func dismantleUIView(_ uiView: SampleBufferVideoView, coordinator: ()) {
        _ = uiView.display(nil, isActive: false)
    }
}

/// Uses actual live remote video for background playback, including when muted.
/// Closing/pausing PiP removes that background execution opportunity; it does
/// not fabricate silent audio or repeatedly request background task time.
final class RemotePictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
                                    AVPictureInPictureSampleBufferPlaybackDelegate {
    private var controller: AVPictureInPictureController?
    private var videoView: SampleBufferVideoView?
    private var sessionActive = false
    private var starting = false
    private var paused = false
    var requestFrame: (() -> Void)?
    var restoreInterface: (() -> Bool)?
    var playbackChanged: ((Bool) -> Void)?
    var failed: (() -> Void)?

    var isRendering: Bool {
        sessionActive && !paused && (starting || controller?.isPictureInPictureActive == true)
    }
    var isPaused: Bool { paused && controller?.isPictureInPictureActive == true }

    func attach(_ view: SampleBufferVideoView) {
        guard videoView !== view else { return }
        controller?.stopPictureInPicture()
        controller?.delegate = nil
        videoView = view
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: view.videoLayer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = sessionActive
        self.controller = controller
    }

    func beginSession() {
        guard !sessionActive else { return }
        sessionActive = true
        paused = false
        // PiP needs an active playback session even when the remote is muted.
        // There is no generated audio: only received desktop audio is played.
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try audio.setActive(true)
        } catch {
            NSLog("CrossDesk could not activate Picture in Picture audio session: %@", error.localizedDescription)
        }
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        controller?.invalidatePlaybackState()
    }

    func endSession() {
        sessionActive = false
        starting = false
        paused = false
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        controller?.stopPictureInPicture()
        controller?.invalidatePlaybackState()
        _ = videoView?.display(nil, isActive: false)
    }

    func didBecomeActive() {
        paused = false
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.invalidatePlaybackState()
        playbackChanged?(true)
    }

    @discardableResult
    func display(_ buffer: CVPixelBuffer) -> Bool {
        guard isRendering else { return false }
        return videoView?.display(buffer, isActive: true) ?? false
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard self.controller === controller, sessionActive else { return }
        starting = true
        requestFrame?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard self.controller === controller else { return }
        starting = false
        if !sessionActive { controller.stopPictureInPicture() }
        else { requestFrame?() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                   failedToStartPictureInPictureWithError error: Error) {
        guard self.controller === controller else { return }
        starting = false
        NSLog("CrossDesk Picture in Picture could not start: %@", error.localizedDescription)
        failed?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard self.controller === controller else { return }
        starting = false
        paused = false
        playbackChanged?(true)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        completion(sessionActive && (restoreInterface?() ?? false))
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        playbackChanged?(playing)
        if playing { requestFrame?() }
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        sessionActive ? CMTimeRange(start: .zero, duration: .positiveInfinity) : .invalid
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        !sessionActive || paused
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                   didTransitionToRenderSize newRenderSize: CMVideoDimensions) { }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                   skipByInterval skipInterval: CMTime, completion: @escaping () -> Void) {
        completion() // Live desktop video has no seekable history.
    }
}

final class SampleBufferVideoView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var videoLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    private var lastPixelBuffer: CVPixelBuffer?
    private var renderingActive = false
    private var submittedFrames: UInt64 = 0
    private var droppedFrames: UInt64 = 0

    /// Frames arriving faster than this are discarded before they reach the
    /// display layer. `0` disables the cap. The remote capture frame rate is
    /// negotiated separately; this only bounds local presentation work.
    var frameRateLimit = 0
    private var lastSubmissionTime: CFTimeInterval = 0

    /// `AVSampleBufferDisplayLayer` has no frame-rate property. The documented
    /// way to keep a present-driven view above 60 Hz on a ProMotion panel is an
    /// active `CADisplayLink` whose `preferredFrameRateRange` states the intent,
    /// together with `CADisableMinimumFrameDurationOnPhone` (already in
    /// Info.plist). Without this the panel idles at 60.
    private var displayLink: CADisplayLink?
    var preferredFrameRate = 0 {
        didSet {
            guard preferredFrameRate != oldValue else { return }
            updateDisplayLink()
        }
    }

    private func updateDisplayLink() {
        // Rendering is inactive outside a session or while backgrounded, so the
        // link must not hold the panel at a high rate then.
        guard renderingActive, preferredFrameRate > 0 else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        // The system clamps to the current panel's maximum, so asking for 120 on
        // a 60 Hz display is harmless.
        let rate = Float(min(preferredFrameRate, 120))
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: rate,
                                                               maximum: rate,
                                                               preferred: rate)
    }

    @objc private func displayLinkTick() { }

    deinit {
        displayLink?.invalidate()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        backgroundColor = .black
        isOpaque = true
        videoLayer.backgroundColor = UIColor.black.cgColor
        // The SwiftUI host gives this view the exact aspect-fit video rect.
        // Filling that rect avoids a second, independently rounded aspect-fit
        // calculation inside AVSampleBufferDisplayLayer. That rounding becomes
        // visibly amplified when the remote desktop is zoomed up to 10x.
        videoLayer.videoGravity = .resize
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                          sourceClock: CMClockGetHostTimeClock(),
                                          timebaseOut: &timebase) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            videoLayer.controlTimebase = timebase
        }
    }

    /// True only when a new buffer was submitted; no presentation timestamp is
    /// exposed by this display layer, so latency ends at submission like the
    /// desktop renderer's submission fallback.
    func display(_ pixelBuffer: CVPixelBuffer?, isActive: Bool) -> Bool {
        if renderingActive != isActive {
            renderingActive = isActive
            // Backgrounding can invalidate the display layer without changing
            // the retained frame. Clear the queue and allow that frame to be
            // submitted again when the scene becomes active.
            lastPixelBuffer = nil
            videoLayer.flushAndRemoveImage()
            updateDisplayLink()
        }

        guard let pixelBuffer else {
            lastPixelBuffer = nil
            submittedFrames = 0
            droppedFrames = 0
            videoLayer.flushAndRemoveImage()
            return false
        }
        guard renderingActive else { return false }

        // Check recovery before deduplicating frames: a failed layer may need
        // to display the same buffer again even if no new decoded frame arrives.
        if videoLayer.status == .failed || videoLayer.requiresFlushToResumeDecoding {
            NSLog("CrossDesk video layer failed: %@",
                  videoLayer.error?.localizedDescription ?? "unknown error")
            videoLayer.flush()
            lastPixelBuffer = nil
        }

        // SwiftUI can refresh for unrelated status fields. Only deduplicate a
        // frame after it was actually submitted to a healthy, active layer.
        guard lastPixelBuffer !== pixelBuffer else { return false }

        // Never let AVSampleBufferDisplayLayer turn temporary rendering
        // pressure into seconds of latency. Its queued buffers are already
        // stale by the time it stops accepting more data, so discard them and
        // present the newest decoded IOSurface instead.
        if !videoLayer.isReadyForMoreMediaData {
            droppedFrames &+= 1
            videoLayer.flush()
            if droppedFrames == 1 || droppedFrames.isMultiple(of: 300) {
                NSLog("CrossDesk dropped stale display frames: %llu",
                      droppedFrames)
            }
        }
        guard videoLayer.isReadyForMoreMediaData else { return false }

        // Apply the optional display cap after the readiness check so a capped
        // frame is skipped by choice, not because the layer was back-pressured.
        // Returning false also keeps `lastPixelBuffer` unset, letting the same
        // buffer be presented once the interval has elapsed if no newer frame
        // arrives.
        if frameRateLimit > 0 {
            let now = CACurrentMediaTime()
            if now - lastSubmissionTime < 1.0 / Double(frameRateLimit) {
                return false
            }
            lastSubmissionTime = now
        }

        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        ) == noErr, let formatDescription else {
            NSLog("CrossDesk could not create a video format description")
            return false
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            NSLog("CrossDesk could not create a video sample buffer")
            return false
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let attachment = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                attachment,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        videoLayer.enqueue(sampleBuffer)
        lastPixelBuffer = pixelBuffer
        submittedFrames &+= 1
        if submittedFrames == 1 || submittedFrames.isMultiple(of: 300) {
            NSLog("CrossDesk presented video frame %llu (%zu x %zu)",
                  submittedFrames,
                  CVPixelBufferGetWidth(pixelBuffer),
                  CVPixelBufferGetHeight(pixelBuffer))
        }
        if submittedFrames == 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                NSLog("CrossDesk video layer status=%ld error=%@",
                      self.videoLayer.status.rawValue,
                      self.videoLayer.error?.localizedDescription ?? "none")
            }
        }
        return true
    }
}
