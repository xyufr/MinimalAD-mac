//! H.264 and AAC in an MP4 file, written by AVFoundation with the hardware encoder.
use minimalad_recorder::{AudioTimeline, VideoFormat, FRAME_RATE};
use objc2::{rc::Retained, runtime::AnyObject};
use objc2_av_foundation::*;
use objc2_core_audio_types::{
    kAudioFormatFlagIsPacked, kAudioFormatFlagIsSignedInteger, kAudioFormatLinearPCM, kAudioFormatMPEG4AAC,
    AudioStreamBasicDescription,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{
    CMAudioFormatDescription, CMAudioFormatDescriptionCreate, CMAudioSampleBufferCreateReadyWithPacketDescriptions,
    CMBlockBuffer, CMSampleBuffer, CMTime,
};
use objc2_core_video::{
    kCVPixelBufferHeightKey, kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA,
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferLockBaseAddress,
    CVPixelBufferLockFlags, CVPixelBufferPool, CVPixelBufferUnlockBaseAddress,
};
use objc2_foundation::{NSDictionary, NSError, NSNumber, NSString, NSURL};
use std::{
    path::{Path, PathBuf},
    ptr::{null, null_mut, NonNull},
    sync::mpsc,
    time::Duration,
};

#[link(name = "AVFAudio", kind = "framework")]
extern "C" {
    static AVFormatIDKey: &'static NSString;
    static AVSampleRateKey: &'static NSString;
    static AVNumberOfChannelsKey: &'static NSString;
    static AVEncoderBitRateKey: &'static NSString;
}

const BYTES_PER_FRAME: usize = 2 * AudioTimeline::CHANNELS;
type Settings = Retained<NSDictionary<NSString, AnyObject>>;

fn settings(entries: &[(&NSString, &AnyObject)]) -> Settings {
    let (keys, values): (Vec<&NSString>, Vec<&AnyObject>) = entries.iter().copied().unzip();
    NSDictionary::from_slices(&keys, &values)
}

fn int(v: i32) -> Retained<NSNumber> {
    NSNumber::new_i32(v)
}

fn text(error: Option<Retained<NSError>>) -> String {
    error.map_or_else(|| "AVAssetWriter".into(), |e| e.localizedDescription().to_string())
}

pub struct Mp4 {
    temp: PathBuf,
    writer: Retained<AVAssetWriter>,
    video: Retained<AVAssetWriterInput>,
    adaptor: Retained<AVAssetWriterInputPixelBufferAdaptor>,
    audio: Option<(Retained<AVAssetWriterInput>, CFRetained<CMAudioFormatDescription>)>,
    format: VideoFormat,
}

#[allow(deprecated)] // the renamed function is not in the bindings
impl Mp4 {
    /// The file must not exist yet.
    pub fn new(path: &Path, format: VideoFormat, with_audio: bool) -> Result<Self, String> {
        let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
        // SAFETY: the constants are exported by the frameworks on every supported system, and each setting has the
        // type that its key documents.
        unsafe {
            let writer = AVAssetWriter::assetWriterWithURL_fileType_error(&url, AVFileTypeMPEG4.unwrap())
                .map_err(|e| e.localizedDescription().to_string())?;
            writer.setShouldOptimizeForNetworkUse(true);
            // That needs a second file, which must not appear next to the video. The folder is this recording's own,
            // and `Drop` removes it.
            let temp = std::env::temp_dir().join(format!("minimalad-recording-{}", std::process::id()));
            std::fs::create_dir_all(&temp).map_err(|e| e.to_string())?;
            let folder = NSURL::fileURLWithPath(&NSString::from_str(&temp.to_string_lossy()));
            writer.setDirectoryForTemporaryFiles(Some(&folder));
            let compression = settings(&[
                (AVVideoAverageBitRateKey.unwrap(), &int(format.bit_rate)),
                (AVVideoExpectedSourceFrameRateKey.unwrap(), &int(FRAME_RATE)),
                (AVVideoMaxKeyFrameIntervalDurationKey.unwrap(), &int(2)),
                (AVVideoProfileLevelKey.unwrap(), AVVideoProfileLevelH264HighAutoLevel.unwrap()),
            ]);
            let color = settings(&[
                (AVVideoColorPrimariesKey.unwrap(), AVVideoColorPrimaries_ITU_R_709_2.unwrap()),
                (AVVideoTransferFunctionKey.unwrap(), AVVideoTransferFunction_ITU_R_709_2.unwrap()),
                (AVVideoYCbCrMatrixKey.unwrap(), AVVideoYCbCrMatrix_ITU_R_709_2.unwrap()),
            ]);
            let video = settings(&[
                (AVVideoColorPropertiesKey.unwrap(), &color),
                (AVVideoCodecKey.unwrap(), AVVideoCodecTypeH264.unwrap()),
                (AVVideoWidthKey.unwrap(), &int(format.width)),
                (AVVideoHeightKey.unwrap(), &int(format.height)),
                (AVVideoCompressionPropertiesKey.unwrap(), &compression),
            ]);
            let video = AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings(
                AVMediaTypeVideo.unwrap(),
                Some(&video),
            );
            video.setExpectsMediaDataInRealTime(true);
            if !writer.canAddInput(&video) {
                return Err("H.264".into());
            }
            writer.addInput(&video);
            let key = |k: &'static objc2_core_foundation::CFString| -> &'static NSString { k.as_ref() };
            let source = settings(&[
                (key(kCVPixelBufferPixelFormatTypeKey), &NSNumber::new_u32(kCVPixelFormatType_32BGRA)),
                (key(kCVPixelBufferWidthKey), &int(format.width)),
                (key(kCVPixelBufferHeightKey), &int(format.height)),
            ]);
            let adaptor = AVAssetWriterInputPixelBufferAdaptor::assetWriterInputPixelBufferAdaptorWithAssetWriterInput_sourcePixelBufferAttributes(&video, Some(&source));
            let audio = if with_audio { Self::add_audio(&writer) } else { None };
            if !writer.startWriting() {
                return Err(text(writer.error()));
            }
            writer.startSessionAtSourceTime(CMTime::new(0, FRAME_RATE));
            Ok(Self { temp, writer, video, adaptor, audio, format })
        }
    }

    unsafe fn add_audio(
        writer: &AVAssetWriter,
    ) -> Option<(Retained<AVAssetWriterInput>, CFRetained<CMAudioFormatDescription>)> {
        // SAFETY: as in `new`; the description is created with a retain count of one.
        unsafe {
            let settings = settings(&[
                (AVFormatIDKey, &NSNumber::new_u32(kAudioFormatMPEG4AAC)),
                (AVSampleRateKey, &int(AudioTimeline::SAMPLE_RATE as i32)),
                (AVNumberOfChannelsKey, &int(AudioTimeline::CHANNELS as i32)),
                (AVEncoderBitRateKey, &int(128_000)),
            ]);
            let input = AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings(
                AVMediaTypeAudio.unwrap(),
                Some(&settings),
            );
            input.setExpectsMediaDataInRealTime(true);
            let mut pcm = AudioStreamBasicDescription {
                mSampleRate: AudioTimeline::SAMPLE_RATE as f64,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: BYTES_PER_FRAME as u32,
                mFramesPerPacket: 1,
                mBytesPerFrame: BYTES_PER_FRAME as u32,
                mChannelsPerFrame: AudioTimeline::CHANNELS as u32,
                mBitsPerChannel: 16,
                mReserved: 0,
            };
            let mut description: *const CMAudioFormatDescription = null();
            CMAudioFormatDescriptionCreate(
                None,
                NonNull::from(&mut pcm),
                0,
                null(),
                0,
                null(),
                None,
                NonNull::from(&mut description),
            );
            let description = CFRetained::from_raw(NonNull::new(description.cast_mut())?);
            if !writer.canAddInput(&input) {
                return None;
            }
            writer.addInput(&input);
            Some((input, description))
        }
    }

    pub fn has_audio(&self) -> bool {
        self.audio.is_some()
    }

    /// Whether the encoder keeps up. Frames that come while it does not are left out.
    pub fn is_ready(&self) -> bool {
        // SAFETY: plain getters.
        unsafe { self.writer.status() == AVAssetWriterStatus::Writing && self.video.isReadyForMoreMediaData() }
    }

    pub fn error(&self) -> Option<String> {
        // SAFETY: plain getters.
        unsafe { (self.writer.status() == AVAssetWriterStatus::Failed).then(|| text(self.writer.error())) }
    }

    /// Appends a frame without a copy.
    pub fn frame(&self, buffer: &CVPixelBuffer, index: i64) -> bool {
        // SAFETY: the caller checked `is_ready`, and nobody writes to the buffer any more.
        unsafe { self.adaptor.appendPixelBuffer_withPresentationTime(buffer, CMTime::new(index, FRAME_RATE)) }
    }

    /// Copies a frame into a recycled buffer, so that `draw` can change it. `draw` gets the pixels and their stride.
    pub fn changed_frame(&self, source: &CVPixelBuffer, index: i64, draw: impl FnOnce(&mut [u32], usize)) -> bool {
        let read = CVPixelBufferLockFlags::ReadOnly;
        let write = CVPixelBufferLockFlags(0);
        // SAFETY: both buffers have the size of `format` in 32-bit pixels and stay locked while they are used. The
        // target is new, so nobody else looks at it.
        unsafe {
            let Some(pool) = self.adaptor.pixelBufferPool() else { return false };
            let mut target: *mut CVPixelBuffer = null_mut();
            CVPixelBufferPool::create_pixel_buffer(None, &pool, NonNull::from(&mut target));
            let Some(target) = NonNull::new(target).map(|t| CFRetained::from_raw(t)) else { return false };
            if CVPixelBufferLockBaseAddress(source, read) != 0 {
                return false;
            }
            let ok = CVPixelBufferLockBaseAddress(&target, write) == 0;
            if ok {
                let (from, to) = (CVPixelBufferGetBaseAddress(source), CVPixelBufferGetBaseAddress(&target));
                let (a, b) = (CVPixelBufferGetBytesPerRow(source), CVPixelBufferGetBytesPerRow(&target));
                let (row, height) = (self.format.width as usize * 4, self.format.height as usize);
                if a == b {
                    std::ptr::copy_nonoverlapping(from.cast::<u8>(), to.cast::<u8>(), a * (height - 1) + row);
                } else {
                    for y in 0..height {
                        std::ptr::copy_nonoverlapping(from.byte_add(y * a), to.byte_add(y * b), row);
                    }
                }
                draw(std::slice::from_raw_parts_mut(to.cast(), b / 4 * height), b / 4);
                CVPixelBufferUnlockBaseAddress(&target, write);
            }
            CVPixelBufferUnlockBaseAddress(source, read);
            ok && self.frame(&target, index)
        }
    }

    /// Appends stereo samples, or silence, starting at a position in audio frames.
    pub fn audio(&self, samples: Option<&[i16]>, frames: usize, start: i64) {
        const CHUNK: usize = 4800;
        let Some((input, description)) = &self.audio else { return };
        let mut done = 0;
        while done < frames {
            let count = (frames - done).min(CHUNK);
            // SAFETY: the block owns its memory, which is filled completely before it is used; `samples` holds
            // `frames` frames.
            unsafe {
                if self.writer.status() != AVAssetWriterStatus::Writing || !input.isReadyForMoreMediaData() {
                    return;
                }
                let bytes = count * BYTES_PER_FRAME;
                let mut block: *mut CMBlockBuffer = null_mut();
                CMBlockBuffer::create_with_memory_block(
                    None,
                    null_mut(),
                    bytes,
                    None,
                    null(),
                    0,
                    bytes,
                    0,
                    NonNull::from(&mut block),
                );
                let Some(block) = NonNull::new(block).map(|b| CFRetained::from_raw(b)) else { return };
                match samples {
                    Some(s) => {
                        let part = &s[done * AudioTimeline::CHANNELS..(done + count) * AudioTimeline::CHANNELS];
                        CMBlockBuffer::replace_data_bytes(NonNull::from(part).cast(), &block, 0, bytes)
                    }
                    None => CMBlockBuffer::fill_data_bytes(0, &block, 0, bytes),
                };
                let time = CMTime::new(start + done as i64, AudioTimeline::SAMPLE_RATE as i32);
                let mut sample: *mut CMSampleBuffer = null_mut();
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    None,
                    &block,
                    description,
                    count as isize,
                    time,
                    null(),
                    NonNull::from(&mut sample),
                );
                if let Some(sample) = NonNull::new(sample).map(|s| CFRetained::from_raw(s)) {
                    input.appendSampleBuffer(&sample);
                }
            }
            done += count;
        }
    }

    /// Completes the file, whose last frame ends at `frames`. Blocks.
    pub fn finish(self, frames: i64) -> Result<(), String> {
        let (tx, rx) = mpsc::channel();
        let block = block2::RcBlock::new(move || {
            let _ = tx.send(());
        });
        // SAFETY: no input gets data after it was marked as finished.
        unsafe {
            if self.writer.status() == AVAssetWriterStatus::Writing {
                self.writer.endSessionAtSourceTime(CMTime::new(frames, FRAME_RATE));
                self.video.markAsFinished();
                if let Some((audio, _)) = &self.audio {
                    audio.markAsFinished();
                }
                self.writer.finishWritingWithCompletionHandler(&block);
                let _ = rx.recv_timeout(Duration::from_secs(60));
            }
            if self.writer.status() == AVAssetWriterStatus::Completed {
                Ok(())
            } else {
                Err(text(self.writer.error()))
            }
        }
    }
}

impl Drop for Mp4 {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.temp);
    }
}
