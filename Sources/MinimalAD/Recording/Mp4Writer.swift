import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import MinimalADCore

/// Writes H.264 video and AAC stereo audio into a standard MP4 file using native AVAssetWriter.
final class Mp4Writer: @unchecked Sendable {
    enum WriterError: LocalizedError {
        case cannotAddVideoInput
        case cannotAddAudioInput
        case cannotStartWriting(String)
        case pixelBufferAllocationFailed
        case finishFailed(String)

        var errorDescription: String? {
            switch self {
            case .cannotAddVideoInput: return "Could not configure H.264 video encoder."
            case .cannotAddAudioInput: return "Could not configure AAC audio encoder."
            case .cannotStartWriting(let msg): return msg
            case .pixelBufferAllocationFailed: return "Could not allocate video frame buffer."
            case .finishFailed(let msg): return msg
            }
        }
    }

    let format: VideoFormat
    let hasAudioTrack: Bool

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let pcmFormatDesc: CMAudioFormatDescription?
    private var sessionStarted: Bool = false
    private var lastVideoFrameIndex: Int64 = -1

    init(url: URL, format: VideoFormat, includeAudio: Bool) throws {
        self.format = format

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let assetWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)
        assetWriter.shouldOptimizeForNetworkUse = true

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: format.width,
            AVVideoHeightKey: format.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: format.bitRate,
                AVVideoExpectedSourceFrameRateKey: VideoFormat.frameRate,
                AVVideoMaxKeyFrameIntervalKey: VideoFormat.frameRate * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ] as [String: Any]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(vInput) else {
            throw WriterError.cannotAddVideoInput
        }
        assetWriter.add(vInput)

        let sourcePixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: format.width,
            kCVPixelBufferHeightKey as String: format.height,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelAttributes
        )

        var aInput: AVAssetWriterInput?
        var desc: CMAudioFormatDescription?
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioTimeline.sampleRate,
                AVNumberOfChannelsKey: AudioTimeline.channels,
                AVEncoderBitRateKey: 128_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if assetWriter.canAdd(input) {
                assetWriter.add(input)
                aInput = input

                var asbd = AudioStreamBasicDescription(
                    mSampleRate: Float64(AudioTimeline.sampleRate),
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                    mBytesPerPacket: UInt32(AudioTimeline.bytesPerFrame),
                    mFramesPerPacket: 1,
                    mBytesPerFrame: UInt32(AudioTimeline.bytesPerFrame),
                    mChannelsPerFrame: UInt32(AudioTimeline.channels),
                    mBitsPerChannel: 16,
                    mReserved: 0
                )
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: 0,
                    magicCookie: nil,
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            }
        }

        self.writer = assetWriter
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.audioInput = aInput
        self.pcmFormatDesc = desc
        self.hasAudioTrack = (aInput != nil && desc != nil)

        guard assetWriter.startWriting() else {
            let msg = assetWriter.error?.localizedDescription ?? "AVAssetWriter failed to start."
            throw WriterError.cannotStartWriting(msg)
        }
    }

    private func ensureSessionStarted() {
        if !sessionStarted {
            writer.startSession(atSourceTime: .zero)
            sessionStarted = true
        }
    }

    /// Appends one BGRA video frame at `frameIndex` (timescale = `VideoFormat.frameRate`),
    /// copying from `sourceBGRA` and applying in-place pointer effects before encoding.
    func writeVideoFrame(
        sourceBGRA: [UInt8],
        sourceBytesPerRow: Int,
        frameIndex: Int64,
        applyEffects: (UnsafeMutableBufferPointer<UInt32>, Int, Int, Int) -> Void
    ) {
        guard writer.status == .writing else { return }
        guard frameIndex > lastVideoFrameIndex else { return }
        ensureSessionStarted()
        guard videoInput.isReadyForMoreMediaData else { return }

        var pixelBufferOpt: CVPixelBuffer?
        if let pool = pixelBufferAdaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOpt)
        }
        if pixelBufferOpt == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                format.width,
                format.height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBufferOpt
            )
        }
        guard let pixelBuffer = pixelBufferOpt else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let dstRaw = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let rowBytesToCopy = min(sourceBytesPerRow, min(dstBytesPerRow, format.width * 4))

        sourceBGRA.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else { return }
            let maxSrcRows = srcRaw.count / max(1, sourceBytesPerRow)
            let rows = min(format.height, maxSrcRows)
            for y in 0..<rows {
                memcpy(
                    dstRaw.advanced(by: y * dstBytesPerRow),
                    srcBase.advanced(by: y * sourceBytesPerRow),
                    rowBytesToCopy
                )
            }
        }

        let stridePixels = dstBytesPerRow / 4
        let typedPtr = dstRaw.assumingMemoryBound(to: UInt32.self)
        let buf = UnsafeMutableBufferPointer(start: typedPtr, count: stridePixels * format.height)
        applyEffects(buf, format.width, format.height, stridePixels)

        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(VideoFormat.frameRate))
        if pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastVideoFrameIndex = frameIndex
        }
    }

    /// Appends interleaved 16-bit stereo 48kHz PCM samples (or silence when `samples == nil`).
    func writeAudioPCM(samples: [Int16]?, offsetFrames: Int = 0, frameCount: Int, startFrame: Int64) {
        guard hasAudioTrack,
              let audioInput,
              let formatDesc = pcmFormatDesc,
              writer.status == .writing,
              frameCount > 0 else {
            return
        }
        ensureSessionStarted()

        let chunkSize = 4800 // 100 ms chunks
        var remaining = frameCount
        var curOffset = offsetFrames
        var curStart = startFrame

        while remaining > 0 {
            let count = min(remaining, chunkSize)
            if audioInput.isReadyForMoreMediaData {
                let byteCount = count * AudioTimeline.bytesPerFrame
                var blockBuffer: CMBlockBuffer?
                let status = CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteCount,
                    flags: 0,
                    blockBufferOut: &blockBuffer
                )
                if status == kCMBlockBufferNoErr, let blockBuffer {
                    if let samples {
                        let sampleOffset = curOffset * AudioTimeline.channels
                        if sampleOffset + count * AudioTimeline.channels <= samples.count {
                            samples.withUnsafeBytes { raw in
                                if let base = raw.baseAddress {
                                    let ptr = base.advanced(by: curOffset * AudioTimeline.bytesPerFrame)
                                    CMBlockBufferReplaceDataBytes(
                                        with: ptr,
                                        blockBuffer: blockBuffer,
                                        offsetIntoDestination: 0,
                                        dataLength: byteCount
                                    )
                                }
                            }
                        } else {
                            CMBlockBufferFillDataBytes(
                                with: 0,
                                blockBuffer: blockBuffer,
                                offsetIntoDestination: 0,
                                dataLength: byteCount
                            )
                        }
                    } else {
                        CMBlockBufferFillDataBytes(
                            with: 0,
                            blockBuffer: blockBuffer,
                            offsetIntoDestination: 0,
                            dataLength: byteCount
                        )
                    }

                    let pts = CMTime(value: curStart, timescale: CMTimeScale(AudioTimeline.sampleRate))
                    var sampleBuffer: CMSampleBuffer?
                    let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: blockBuffer,
                        formatDescription: formatDesc,
                        sampleCount: count,
                        presentationTimeStamp: pts,
                        packetDescriptions: nil,
                        sampleBufferOut: &sampleBuffer
                    )
                    if sbStatus == noErr, let sampleBuffer {
                        _ = audioInput.append(sampleBuffer)
                    }
                }
            }
            remaining -= count
            curOffset += count
            curStart += Int64(count)
        }
    }

    func complete() async throws {
        if !sessionStarted {
            writer.cancelWriting()
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }
        if writer.status == .failed {
            throw WriterError.finishFailed(writer.error?.localizedDescription ?? "Failed to finalize MP4 file.")
        }
    }
}
