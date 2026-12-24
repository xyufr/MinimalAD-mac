import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import CoreVideo
import MinimalADCore

struct RecordingDisplayInfo: Sendable {
    let displayID: CGDirectDisplayID
    let screenFrameAppKit: CGRect
    let cgBounds: CGRect
    let scale: Double
    let pixelBounds: PixelRect

    @MainActor
    static func from(screen: NSScreen) -> RecordingDisplayInfo? {
        guard let idNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(idNum.uint32Value)
        let scale = Double(screen.backingScaleFactor)
        let cgBounds = CGDisplayBounds(displayID)
        let pixW = max(1, Int(round(Double(screen.frame.width) * scale)))
        let pixH = max(1, Int(round(Double(screen.frame.height) * scale)))
        return RecordingDisplayInfo(
            displayID: displayID,
            screenFrameAppKit: screen.frame,
            cgBounds: cgBounds,
            scale: scale,
            pixelBounds: PixelRect(x: 0, y: 0, width: pixW, height: pixH)
        )
    }

    @MainActor
    static func allDisplays() -> [RecordingDisplayInfo] {
        NSScreen.screens.compactMap { from(screen: $0) }
    }
}

/// Records an area of a display to an MP4 file (H.264 + AAC system audio) with live mouse effects.
final class ScreenRecorder: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.xyufr.MinimalAD.ScreenRecorder", qos: .userInitiated)
    private let newPath: @Sendable () -> URL
    private let clickMonitor = MouseClickMonitor()

    // Area in display-local top-left physical pixels
    private var _areaPixels: PixelRect
    private var _display: RecordingDisplayInfo
    private var _isStarted: Bool = false
    private var _isStopping: Bool = false
    private var _isCanceled: Bool = false
    private var _isPaused: Bool = false
    private var _isMuted: Bool = false
    private var _mouseEffect: MouseEffect = .colors
    private var _isSoundAvailable: Bool = true
    private var _outputURL: URL?
    private var _ignoredWindowNumbers: Set<Int> = []

    // Monotonic elapsed active clock (does not advance while paused)
    private var clockRunning: Bool = false
    private var clockResumeTime: TimeInterval = 0
    private var clockAccumulated: TimeInterval = 0

    // Pipeline state (accessed only on `queue`)
    private var stream: SCStream?
    private var mp4Writer: Mp4Writer?
    private var audioTimeline = AudioTimeline()
    private var pointerEffects: PointerEffects?
    private var latestFrameBGRA: [UInt8] = []
    private var latestFrameBytesPerRow: Int = 0
    private var hasReceivedFrame: Bool = false
    private var videoFormat: VideoFormat?
    private var frameTimer: DispatchSourceTimer?
    private var lastWrittenFrameIndex: Int64 = -1
    private var pipelineError: Error?
    private var activityToken: NSObjectProtocol?

    // Lifecycle completion
    private var finishedContinuations: [CheckedContinuation<Void, Error>] = []
    private var finishedResult: Result<Void, Error>?

    var onStarted: (@MainActor () -> Void)?
    var onStopping: (@MainActor () -> Void)?

    init(areaPixels: PixelRect, display: RecordingDisplayInfo, initialEffect: MouseEffect, newPath: @escaping @Sendable () -> URL) {
        self._areaPixels = areaPixels
        self._display = display
        self._mouseEffect = initialEffect
        self.newPath = newPath
        super.init()
    }

    var areaPixels: PixelRect {
        lock.lock(); defer { lock.unlock() }
        return _areaPixels
    }

    var display: RecordingDisplayInfo {
        lock.lock(); defer { lock.unlock() }
        return _display
    }

    var isStarted: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isStarted
    }

    var isCanceled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isCanceled
    }

    var outputURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return _outputURL
    }

    var isSoundAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isSoundAvailable
    }

    var isMuted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isMuted }
        set { lock.lock(); _isMuted = newValue; lock.unlock() }
    }

    var mouseEffect: MouseEffect {
        get { lock.lock(); defer { lock.unlock() }; return _mouseEffect }
        set { lock.lock(); _mouseEffect = newValue; lock.unlock() }
    }

    var isPaused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isPaused }
        set {
            lock.lock()
            if _isPaused != newValue {
                _isPaused = newValue
                if _isStarted {
                    let now = ProcessInfo.processInfo.systemUptime
                    if newValue {
                        if clockRunning {
                            clockAccumulated += max(0, now - clockResumeTime)
                            clockRunning = false
                        }
                    } else if !clockRunning && !_isStopping {
                        clockResumeTime = now
                        clockRunning = true
                    }
                }
            }
            lock.unlock()
        }
    }

    var elapsed: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if clockRunning {
            return clockAccumulated + max(0, ProcessInfo.processInfo.systemUptime - clockResumeTime)
        }
        return clockAccumulated
    }

    func setArea(_ areaPixels: PixelRect, display: RecordingDisplayInfo) {
        lock.lock()
        if !_isStarted {
            _areaPixels = areaPixels
            _display = display
        }
        lock.unlock()
    }

    func setIgnoredWindows(windowNumbers: Set<Int>, framesAppKit: [NSRect]) {
        lock.lock()
        _ignoredWindowNumbers = windowNumbers
        lock.unlock()
        clickMonitor.setIgnoredWindows(windowNumbers: windowNumbers, framesAppKit: framesAppKit)
    }

    func waitUntilFinished() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result = finishedResult {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                finishedContinuations.append(continuation)
                lock.unlock()
            }
        }
    }

    @MainActor
    func start() {
        lock.lock()
        guard !_isStarted && !_isStopping else {
            lock.unlock()
            return
        }
        _isStarted = true
        let area = _areaPixels
        let disp = _display
        let ignored = _ignoredWindowNumbers
        lock.unlock()

        clickMonitor.start()
        onStarted?()

        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.beginRecording(area: area, display: disp, ignoredWindowNumbers: ignored)
        }
    }

    @MainActor
    func cancel() {
        lock.lock()
        guard !_isStopping else {
            lock.unlock()
            return
        }
        _isCanceled = true
        lock.unlock()
        stop()
    }

    @MainActor
    func stop() {
        lock.lock()
        guard !_isStopping else {
            lock.unlock()
            return
        }
        _isStopping = true
        let wasStarted = _isStarted
        if clockRunning {
            clockAccumulated += max(0, ProcessInfo.processInfo.systemUptime - clockResumeTime)
            clockRunning = false
        }
        lock.unlock()

        onStopping?()

        if !wasStarted {
            clickMonitor.stop()
            resolveFinished(.success(()))
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.finalizeRecording()
        }
    }

    /// Synchronous best-effort wait for app termination so the MP4 moov atom is written.
    func finishBlocking(timeoutSeconds: Double = 10) {
        let sem = DispatchSemaphore(value: 0)
        Task.detached { [weak self] in
            guard let self else { sem.signal(); return }
            await MainActor.run { self.stop() }
            try? await self.waitUntilFinished()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds)
    }

    // MARK: - Internal Pipeline

    private func beginRecording(area: PixelRect, display: RecordingDisplayInfo, ignoredWindowNumbers: Set<Int>) async {
        let url = newPath()
        lock.withLock {
            _outputURL = url
        }

        do {
            let format = try VideoFormat.forArea(width: area.width, height: area.height)
            let token = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: "MinimalAD Screen Recording"
            )

            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) else {
                throw ScreenCaptureError.noDisplaysFound
            }

            let excludedSCWindows = content.windows.filter { ignoredWindowNumbers.contains(Int($0.windowID)) }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)

            let scale = max(1.0, display.scale)
            let sourceRect = CGRect(
                x: Double(area.x) / scale,
                y: Double(area.y) / scale,
                width: Double(area.width) / scale,
                height: Double(area.height) / scale
            )

            let (startedStream, audioEnabled) = try await startSCStream(
                filter: filter,
                sourceRect: sourceRect,
                format: format
            )

            let writer = try Mp4Writer(url: url, format: format, includeAudio: audioEnabled)

            let alreadyStopping: Bool = lock.withLock {
                _isSoundAvailable = audioEnabled && writer.hasAudioTrack
                if !_isStopping && !_isPaused {
                    clockResumeTime = ProcessInfo.processInfo.systemUptime
                    clockRunning = true
                }
                return _isStopping
            }

            if alreadyStopping {
                try? await startedStream.stopCapture()
                try? await writer.complete()
                try? FileManager.default.removeItem(at: url)
                ProcessInfo.processInfo.endActivity(token)
                await MainActor.run { self.clickMonitor.stop() }
                resolveFinished(.success(()))
                return
            }

            // Discard any click that started the recording
            _ = clickMonitor.drainClicks()

            let effectScale = scale * (Double(format.width) / Double(max(1, area.width)))

            queue.sync {
                self.activityToken = token
                self.stream = startedStream
                self.mp4Writer = writer
                self.videoFormat = format
                self.audioTimeline = AudioTimeline()
                self.pointerEffects = PointerEffects(scale: effectScale)
                self.latestFrameBGRA = [UInt8](repeating: 0, count: format.width * format.height * 4)
                self.latestFrameBytesPerRow = format.width * 4
                self.hasReceivedFrame = false
                self.lastWrittenFrameIndex = -1
                self.startPacingTimer()
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            await MainActor.run { self.clickMonitor.stop() }
            resolveFinished(.failure(error))
        }
    }

    private func startSCStream(
        filter: SCContentFilter,
        sourceRect: CGRect,
        format: VideoFormat
    ) async throws -> (SCStream, Bool) {
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = format.width
        config.height = format.height
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(VideoFormat.frameRate))
        config.queueDepth = 5
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = AudioTimeline.sampleRate
        config.channelCount = AudioTimeline.channels

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)

        do {
            try await scStream.startCapture()
            return (scStream, true)
        } catch {
            // Fall back to video-only if system audio capture cannot start
            let fallbackConfig = SCStreamConfiguration()
            fallbackConfig.sourceRect = sourceRect
            fallbackConfig.width = format.width
            fallbackConfig.height = format.height
            fallbackConfig.scalesToFit = true
            fallbackConfig.pixelFormat = kCVPixelFormatType_32BGRA
            fallbackConfig.showsCursor = true
            fallbackConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(VideoFormat.frameRate))
            fallbackConfig.queueDepth = 5
            fallbackConfig.capturesAudio = false

            let fallbackStream = SCStream(filter: filter, configuration: fallbackConfig, delegate: self)
            try fallbackStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await fallbackStream.startCapture()
            return (fallbackStream, false)
        }
    }

    private func startPacingTimer() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let intervalNs = UInt64(1_000_000_000 / VideoFormat.frameRate)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.onTick()
        }
        frameTimer = timer
        timer.resume()
    }

    private func onTick() {
        guard let writer = mp4Writer, let format = videoFormat, let effects = pointerEffects else { return }

        let now = elapsed
        let paused = isPaused
        let curEffect = mouseEffect
        let area = areaPixels
        let disp = display

        // Always drain clicks (even while paused) so clicks during pause don't appear after resume
        let clicks = clickMonitor.drainClicks()
        effects.effect = curEffect

        if !paused {
            for click in clicks {
                let (vx, vy) = mapCGPointToVideo(
                    cgX: click.cgX,
                    cgY: click.cgY,
                    display: disp,
                    area: area,
                    format: format
                )
                effects.click(x: vx, y: vy, right: click.isRight, now: now)
            }
        }

        // Fill audio silence gap to keep audio track aligned with video
        if writer.hasAudioTrack && !paused {
            let silenceFrames = audioTimeline.fillGap(now: AudioTimeline.toFrames(seconds: now))
            if silenceFrames > 0 {
                writer.writeAudioPCM(
                    samples: nil,
                    frameCount: silenceFrames,
                    startFrame: audioTimeline.position - Int64(silenceFrames)
                )
            }
        }

        guard !paused, hasReceivedFrame else { return }

        let frameIndex = Int64(floor(now * Double(VideoFormat.frameRate)))
        guard frameIndex > lastWrittenFrameIndex else { return }
        lastWrittenFrameIndex = frameIndex

        let pointerState = clickMonitor.currentPointerState()
        let pointerPos: (x: Int, y: Int)?
        if let cgPt = pointerState.cgPoint {
            let mapped = mapCGPointToVideo(
                cgX: Double(cgPt.x),
                cgY: Double(cgPt.y),
                display: disp,
                area: area,
                format: format
            )
            if mapped.x >= -200 && mapped.x <= format.width + 200 && mapped.y >= -200 && mapped.y <= format.height + 200 {
                pointerPos = mapped
            } else {
                pointerPos = nil
            }
        } else {
            pointerPos = nil
        }

        let heldColor: UInt32? = pointerState.leftHeld
            ? PointerEffects.leftColor
            : (pointerState.rightHeld ? PointerEffects.rightColor : nil)

        writer.writeVideoFrame(
            sourceBGRA: latestFrameBGRA,
            sourceBytesPerRow: latestFrameBytesPerRow,
            frameIndex: frameIndex
        ) { buf, width, height, stridePixels in
            effects.draw(
                pixels: buf,
                width: width,
                height: height,
                stridePixels: stridePixels,
                pointer: pointerPos,
                held: heldColor,
                now: now
            )
        }
    }

    private func mapCGPointToVideo(
        cgX: Double,
        cgY: Double,
        display: RecordingDisplayInfo,
        area: PixelRect,
        format: VideoFormat
    ) -> (x: Int, y: Int) {
        let localPxX = (cgX - Double(display.cgBounds.origin.x)) * display.scale
        let localPxY = (cgY - Double(display.cgBounds.origin.y)) * display.scale
        let relX = (localPxX - Double(area.x)) * Double(format.width) / Double(max(1, area.width))
        let relY = (localPxY - Double(area.y)) * Double(format.height) / Double(max(1, area.height))
        return (Int(relX.rounded()), Int(relY.rounded()))
    }

    private func finalizeRecording() async {
        // Wait briefly if beginRecording hasn't attached the stream yet
        var waitCycles = 0
        while waitCycles < 50 {
            let ready = queue.sync { self.stream != nil || self.finishedResult != nil }
            if ready { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            waitCycles += 1
        }

        let (activeStream, activeWriter, token, recordedErr): (SCStream?, Mp4Writer?, NSObjectProtocol?, Error?) = queue.sync {
            frameTimer?.cancel()
            frameTimer = nil

            // Pad audio silence to match final video timestamp
            if let writer = mp4Writer, writer.hasAudioTrack, lastWrittenFrameIndex >= 0 {
                let endSec = Double(lastWrittenFrameIndex + 1) / Double(VideoFormat.frameRate)
                let endFrames = AudioTimeline.toFrames(seconds: endSec)
                let tailSilence = audioTimeline.fillTo(end: endFrames)
                if tailSilence > 0 {
                    writer.writeAudioPCM(
                        samples: nil,
                        frameCount: tailSilence,
                        startFrame: audioTimeline.position - Int64(tailSilence)
                    )
                }
            }

            let s = stream
            let w = mp4Writer
            let t = activityToken
            let e = pipelineError
            stream = nil
            mp4Writer = nil
            activityToken = nil
            return (s, w, t, e)
        }

        if let activeStream {
            try? await activeStream.stopCapture()
        }

        await MainActor.run { self.clickMonitor.stop() }

        if let token {
            ProcessInfo.processInfo.endActivity(token)
        }

        var finalError = recordedErr
        if let activeWriter {
            do {
                try await activeWriter.complete()
            } catch {
                if finalError == nil {
                    finalError = error
                }
            }
        }

        if let err = finalError {
            if let url = outputURL {
                try? FileManager.default.removeItem(at: url)
            }
            resolveFinished(.failure(err))
        } else {
            resolveFinished(.success(()))
        }
    }

    private func resolveFinished(_ result: Result<Void, Error>) {
        lock.lock()
        guard finishedResult == nil else {
            lock.unlock()
            return
        }
        finishedResult = result
        let waiters = finishedContinuations
        finishedContinuations.removeAll()
        lock.unlock()

        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    // MARK: - Audio Conversion Helper

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let writer = mp4Writer, writer.hasAudioTrack else { return }
        if isPaused || isMuted { return }

        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var pcm16 = [Int16](repeating: 0, count: numFrames * AudioTimeline.channels)

        if isFloat {
            if isNonInterleaved && buffers.count >= 1 {
                guard let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
                let rightData = (buffers.count >= 2 ? buffers[1].mData : buffers[0].mData)?.assumingMemoryBound(to: Float.self)
                let availLeft = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let safeFrames = min(numFrames, availLeft)
                for i in 0..<safeFrames {
                    let l = max(-1.0 as Float, min(1.0 as Float, leftData[i]))
                    let r = max(-1.0 as Float, min(1.0 as Float, rightData?[i] ?? l))
                    pcm16[i * 2] = Int16(l * 32767.0)
                    pcm16[i * 2 + 1] = Int16(r * 32767.0)
                }
            } else if buffers.count >= 1, let interleaved = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let availSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let safeFrames = min(numFrames, availSamples / channels)
                for i in 0..<safeFrames {
                    let l = max(-1.0 as Float, min(1.0 as Float, interleaved[i * channels]))
                    let rVal = channels >= 2 ? interleaved[i * channels + 1] : l
                    let r = max(-1.0 as Float, min(1.0 as Float, rVal))
                    pcm16[i * 2] = Int16(l * 32767.0)
                    pcm16[i * 2 + 1] = Int16(r * 32767.0)
                }
            }
        } else if asbd.mBitsPerChannel == 16 && buffers.count >= 1 {
            if !isNonInterleaved, let src = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                let availSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
                let safeFrames = min(numFrames, availSamples / channels)
                for i in 0..<safeFrames {
                    let l = src[i * channels]
                    let r = channels >= 2 ? src[i * channels + 1] : l
                    pcm16[i * 2] = l
                    pcm16[i * 2 + 1] = r
                }
            }
        }

        let packetDuration = Double(numFrames) / Double(AudioTimeline.sampleRate)
        let startSec = max(0, elapsed - packetDuration)
        let (silence, skip) = audioTimeline.add(start: AudioTimeline.toFrames(seconds: startSec), frames: numFrames)
        let rest = numFrames - skip
        if silence > 0 {
            writer.writeAudioPCM(
                samples: nil,
                frameCount: silence,
                startFrame: audioTimeline.position - Int64(rest + silence)
            )
        }
        if rest > 0 {
            writer.writeAudioPCM(
                samples: pcm16,
                offsetFrames: skip,
                frameCount: rest,
                startFrame: audioTimeline.position - Int64(rest)
            )
        }
    }
}

extension ScreenRecorder: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            // Ignore idle/status frames without an image buffer
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let first = attachments.first,
               let statusRaw = first[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let format = videoFormat else {
                return
            }

            CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }

            guard let srcBase = CVPixelBufferGetBaseAddress(imageBuffer) else { return }
            let srcBpr = CVPixelBufferGetBytesPerRow(imageBuffer)
            let srcH = CVPixelBufferGetHeight(imageBuffer)
            let dstBpr = format.width * 4
            let rows = min(format.height, srcH)
            let copyBytes = min(srcBpr, dstBpr)

            latestFrameBGRA.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress else { return }
                for y in 0..<rows {
                    memcpy(
                        dstBase.advanced(by: y * dstBpr),
                        srcBase.advanced(by: y * srcBpr),
                        copyBytes
                    )
                }
            }
            latestFrameBytesPerRow = dstBpr
            hasReceivedFrame = true

        case .audio:
            handleAudioSampleBuffer(sampleBuffer)

        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            self?.pipelineError = error
        }
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}
