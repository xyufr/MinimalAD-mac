//! Records a part of a display with system audio.
//!
//! ScreenCaptureKit delivers on its own queue, which only keeps the newest frame and passes audio through a bounded
//! channel. One thread owns the file: it paces frames, draws the pointer effects and finishes. Frames that did not
//! change are left out, so a still screen costs almost nothing.
use crate::{
    capture::{self, Content, Screen},
    mp4::Mp4,
};
use minimalad_config::MouseEffect;
use minimalad_core::PixelRect;
use minimalad_monitor::diagnostics;
use minimalad_recorder::{interleave, AudioTimeline, PointerEffects, VideoFormat, FRAME_RATE, LEFT_COLOR, RIGHT_COLOR};
use objc2::{
    define_class, msg_send,
    rc::{autoreleasepool, Retained},
    runtime::ProtocolObject,
    AnyThread, DefinedClass,
};
use objc2_core_audio_types::{kAudioFormatFlagIsFloat, kAudioFormatFlagIsNonInterleaved, AudioBuffer, AudioBufferList};
use objc2_core_foundation::{CFRetained, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{kCGColorSpaceSRGB, CGEventSource, CGEventSourceStateID, CGMouseButton};
use objc2_core_media::{CMAudioFormatDescriptionGetStreamBasicDescription, CMBlockBuffer, CMSampleBuffer, CMTime};
use objc2_core_video::{kCVPixelFormatType_32BGRA, CVPixelBuffer};
use objc2_foundation::{ns_string, NSActivityOptions, NSError, NSObject, NSObjectProtocol, NSProcessInfo};
use objc2_screen_capture_kit::{SCStream, SCStreamConfiguration, SCStreamDelegate, SCStreamOutput, SCStreamOutputType};
use std::{
    path::PathBuf,
    ptr::{null_mut, NonNull},
    sync::{
        atomic::{AtomicBool, Ordering::Relaxed},
        mpsc::{self, Receiver, RecvTimeoutError, SyncSender},
        Arc, Condvar, Mutex,
    },
    time::{Duration, Instant},
};

pub struct Job {
    pub screen: Screen,
    /// In pixels of the display.
    pub area: PixelRect,
    /// Numbers of windows that never appear in the video.
    pub hidden: Vec<u32>,
    /// Must not exist yet.
    pub path: PathBuf,
    pub effect: MouseEffect,
}

enum Message {
    /// Interleaved stereo that ended at a time on the recording's clock.
    Audio(Vec<i16>, f64),
    Failed(String),
    Stop,
}

struct Frame(CFRetained<CVPixelBuffer>);
// SAFETY: pixel buffers are reference counted across threads, and nobody writes to a delivered frame.
unsafe impl Send for Frame {}

#[derive(Default)]
struct Clock {
    before: f64,
    since: Option<Instant>,
}

struct Shared {
    clock: Mutex<Clock>,
    paused: AtomicBool,
    muted: AtomicBool,
    sound: AtomicBool,
    stopping: AtomicBool,
    effect: Mutex<MouseEffect>,
    /// Global positions of clicks, and whether it was the right button.
    clicks: Mutex<Vec<(f64, f64, bool)>>,
    /// The newest frame and how many came before it.
    frame: Mutex<(Option<Frame>, u64)>,
    messages: SyncSender<Message>,
    finished: (Mutex<bool>, Condvar),
}

impl Shared {
    fn elapsed(&self) -> f64 {
        let c = self.clock.lock().unwrap();
        c.before + c.since.map_or(0.0, |s| s.elapsed().as_secs_f64())
    }

    fn run_clock(&self, on: bool) {
        let mut c = self.clock.lock().unwrap();
        if on {
            c.since.get_or_insert_with(Instant::now);
        } else if let Some(since) = c.since.take() {
            c.before += since.elapsed().as_secs_f64();
        }
    }
}

pub struct Recorder(Arc<Shared>);

impl Recorder {
    /// Starts at once. `done` runs on the recording's thread when the file is complete or has failed.
    pub fn start(job: Job, done: impl FnOnce(Result<PathBuf, String>) + Send + 'static) -> Self {
        // About five seconds of audio. When the encoder falls behind further, sound is left out, not queued.
        let (tx, rx) = mpsc::sync_channel(256);
        let shared = Arc::new(Shared {
            clock: Mutex::default(),
            paused: AtomicBool::new(false),
            muted: AtomicBool::new(false),
            sound: AtomicBool::new(true),
            stopping: AtomicBool::new(false),
            effect: Mutex::new(job.effect),
            clicks: Mutex::default(),
            frame: Mutex::default(),
            messages: tx,
            finished: (Mutex::new(false), Condvar::new()),
        });
        let s = shared.clone();
        std::thread::Builder::new()
            .name("recorder".into())
            .spawn(move || {
                let options = NSActivityOptions::IdleDisplaySleepDisabled | NSActivityOptions::UserInitiated;
                let reason = ns_string!("Screen recording");
                let activity = NSProcessInfo::processInfo().beginActivityWithOptions_reason(options, reason);
                let result = record(&job, &s, &rx);
                // SAFETY: the token that beginning the activity returned, used once.
                unsafe { NSProcessInfo::processInfo().endActivity(&activity) };
                if result.is_err() {
                    // An unusable file that this recording created itself.
                    let _ = std::fs::remove_file(&job.path);
                }
                *s.finished.0.lock().unwrap() = true;
                s.finished.1.notify_all();
                done(result.map(|()| job.path));
            })
            .expect("a thread can start");
        Self(shared)
    }

    pub fn elapsed(&self) -> f64 {
        self.0.elapsed()
    }

    pub fn is_paused(&self) -> bool {
        self.0.paused.load(Relaxed)
    }

    pub fn set_paused(&self, on: bool) {
        self.0.paused.store(on, Relaxed);
        // The clock starts with the first picture.
        if self.0.frame.lock().unwrap().0.is_some() && !self.0.stopping.load(Relaxed) {
            self.0.run_clock(!on);
        }
    }

    pub fn is_muted(&self) -> bool {
        self.0.muted.load(Relaxed)
    }

    pub fn set_muted(&self, on: bool) {
        self.0.muted.store(on, Relaxed);
    }

    /// False when macOS did not let us record system audio.
    pub fn has_sound(&self) -> bool {
        self.0.sound.load(Relaxed)
    }

    pub fn set_effect(&self, effect: MouseEffect) {
        *self.0.effect.lock().unwrap() = effect;
    }

    /// A mouse click at the pointer.
    pub fn click(&self, right: bool) {
        let (x, y) = capture::pointer();
        self.0.clicks.lock().unwrap().push((x, y, right));
    }

    pub fn stop(&self) {
        if !self.0.stopping.swap(true, Relaxed) {
            self.0.run_clock(false);
            let _ = self.0.messages.try_send(Message::Stop);
        }
    }

    /// Waits for the file, for example before the app quits.
    pub fn wait(&self, limit: Duration) -> bool {
        let done = self.0.finished.0.lock().unwrap();
        *self.0.finished.1.wait_timeout_while(done, limit, |d| !*d).unwrap().0
    }
}

struct OutputIvars(Arc<Shared>);

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and there is no Drop.
    #[unsafe(super(NSObject))]
    #[name = "MADStreamOutput"]
    #[ivars = OutputIvars]
    struct Output;

    unsafe impl NSObjectProtocol for Output {}

    unsafe impl SCStreamOutput for Output {
        #[unsafe(method(stream:didOutputSampleBuffer:ofType:))]
        fn output(&self, _stream: &SCStream, sample: &CMSampleBuffer, kind: SCStreamOutputType) {
            let shared = &self.ivars().0;
            if kind == SCStreamOutputType::Screen {
                // SAFETY: a valid sample. Notices that nothing changed have no picture.
                let Some(buffer) = (unsafe { sample.image_buffer() }) else { return };
                let mut frame = shared.frame.lock().unwrap();
                *frame = (Some(Frame(buffer)), frame.1 + 1);
            } else if kind == SCStreamOutputType::Audio && !shared.paused.load(Relaxed) && !shared.muted.load(Relaxed) {
                if let Some(samples) = pcm(sample) {
                    let _ = shared.messages.try_send(Message::Audio(samples, shared.elapsed()));
                }
            }
        }
    }

    unsafe impl SCStreamDelegate for Output {
        #[unsafe(method(stream:didStopWithError:))]
        fn stopped(&self, _stream: &SCStream, error: &NSError) {
            let _ = self.ivars().0.messages.try_send(Message::Failed(error.localizedDescription().to_string()));
        }
    }
);

/// The sound of a sample as interleaved 16-bit stereo.
fn pcm(sample: &CMSampleBuffer) -> Option<Vec<i16>> {
    #[repr(C, align(16))]
    struct List {
        list: AudioBufferList,
        more: [AudioBuffer; 7],
    }
    // SAFETY: `List` has room for eight buffers and says so. The block keeps their memory alive until it is dropped
    // at the end, and each buffer tells its own size.
    unsafe {
        let description = CMAudioFormatDescriptionGetStreamBasicDescription(&*sample.format_description()?);
        let format = description.as_ref()?;
        if format.mFormatFlags & kAudioFormatFlagIsFloat == 0 || format.mBitsPerChannel != 32 {
            return None;
        }
        let mut list: List = std::mem::zeroed();
        let mut block: *mut CMBlockBuffer = null_mut();
        let status = sample.audio_buffer_list_with_retained_block_buffer(
            null_mut(),
            (&raw mut list).cast(),
            size_of::<List>(),
            None,
            None,
            1,
            &mut block,
        );
        let _block = NonNull::new(block).map(|b| CFRetained::from_raw(b));
        if status != 0 {
            return None;
        }
        let buffers = std::slice::from_raw_parts((&raw const list.list.mBuffers).cast::<AudioBuffer>(), 8);
        let channel = |i: usize| -> &[f32] {
            let b = &buffers[i];
            if b.mData.is_null() {
                return &[];
            }
            std::slice::from_raw_parts(b.mData.cast(), b.mDataByteSize as usize / 4)
        };
        let count = list.list.mNumberBuffers.min(8) as usize;
        if format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
            (count > 0).then(|| interleave(channel(0), channel(usize::from(count > 1))))
        } else {
            let channels = format.mChannelsPerFrame.max(1) as usize;
            let side = |i: usize| -> Vec<f32> { channel(0).iter().skip(i).step_by(channels).copied().collect() };
            (count > 0).then(|| interleave(&side(0), &side(usize::from(channels > 1))))
        }
    }
}

struct Stream(Retained<SCStream>, Retained<Output>);

impl Stream {
    fn start(job: &Job, format: VideoFormat, shared: &Arc<Shared>, audio: bool) -> Result<Self, String> {
        let filter = Content::load().and_then(|c| c.filter_without(job.screen.id, &job.hidden));
        let filter = filter.map_err(|e| e.to_string())?;
        let side = |v: i32| f64::from(v) / job.screen.scale;
        let source = CGRect::new(
            CGPoint::new(side(job.area.x), side(job.area.y)),
            CGSize::new(side(job.area.w), side(job.area.h)),
        );
        let output: Retained<Output> = {
            let this = Output::alloc().set_ivars(OutputIvars(shared.clone()));
            // SAFETY: init is inherited from NSObject.
            unsafe { msg_send![super(this), init] }
        };
        // SAFETY: setters with valid values. The stream and `output` live until after the stream has stopped.
        unsafe {
            let config = SCStreamConfiguration::new();
            config.setSourceRect(source);
            config.setWidth(format.width as usize);
            config.setHeight(format.height as usize);
            config.setScalesToFit(true);
            config.setPixelFormat(kCVPixelFormatType_32BGRA);
            config.setShowsCursor(true);
            config.setColorSpaceName(kCGColorSpaceSRGB);
            config.setMinimumFrameInterval(CMTime::new(1, FRAME_RATE));
            // The encoder holds a few frames too.
            config.setQueueDepth(8);
            config.setCapturesAudio(audio);
            if audio {
                config.setExcludesCurrentProcessAudio(true);
                config.setSampleRate(AudioTimeline::SAMPLE_RATE as isize);
                config.setChannelCount(AudioTimeline::CHANNELS as isize);
            }
            let stream = SCStream::initWithFilter_configuration_delegate(
                SCStream::alloc(),
                filter.native(),
                &config,
                Some(ProtocolObject::from_ref(&*output)),
            );
            let queue = dispatch2::DispatchQueue::new("com.xyufr.MinimalAD.capture", None);
            let kinds = [SCStreamOutputType::Screen, SCStreamOutputType::Audio];
            for kind in &kinds[..if audio { 2 } else { 1 }] {
                stream
                    .addStreamOutput_type_sampleHandlerQueue_error(
                        ProtocolObject::from_ref(&*output),
                        *kind,
                        Some(&queue),
                    )
                    .map_err(|e| e.localizedDescription().to_string())?;
            }
            let (tx, rx) = mpsc::channel();
            let block = block2::RcBlock::new(move |error: *mut NSError| {
                let _ = tx.send(error.as_ref().map(|e| e.localizedDescription().to_string()));
            });
            stream.startCaptureWithCompletionHandler(Some(&block));
            match rx.recv_timeout(Duration::from_secs(10)) {
                Ok(None) => Ok(Self(stream, output)),
                Ok(Some(error)) => Err(error),
                Err(_) => Err("timeout".into()),
            }
        }
    }

    fn stop(self) {
        let (tx, rx) = mpsc::channel();
        let block = block2::RcBlock::new(move |_: *mut NSError| {
            let _ = tx.send(());
        });
        // SAFETY: the block has the signature of the completion handler.
        unsafe { self.0.stopCaptureWithCompletionHandler(Some(&block)) };
        let _ = rx.recv_timeout(Duration::from_secs(5));
        drop(self.1);
    }
}

fn record(job: &Job, shared: &Arc<Shared>, messages: &Receiver<Message>) -> Result<(), String> {
    let format = VideoFormat::for_area(job.area.w, job.area.h).ok_or("The area is too small.")?;
    let (stream, audio) = match Stream::start(job, format, shared, true) {
        Ok(stream) => (stream, true),
        // Without sound rather than not at all.
        Err(_) => (Stream::start(job, format, shared, false)?, false),
    };
    let result = write(job, shared, messages, format, audio);
    stream.stop();
    let (mp4, frames) = result?;
    mp4.finish(frames)
}

/// Where a global position is in the video.
fn in_video((x, y): (f64, f64), job: &Job, display: CGRect, format: VideoFormat) -> (i32, i32) {
    let place = |v: f64, origin: f64, start: i32, size: i32, target: i32| {
        (((v - origin) * job.screen.scale - f64::from(start)) * f64::from(target) / f64::from(size)).round() as i32
    };
    (
        place(x, display.origin.x, job.area.x, job.area.w, format.width),
        place(y, display.origin.y, job.area.y, job.area.h, format.height),
    )
}

fn write(
    job: &Job,
    shared: &Shared,
    messages: &Receiver<Message>,
    format: VideoFormat,
    audio: bool,
) -> Result<(Mp4, i64), String> {
    /// A still picture is written again after this many frames, so that players can seek.
    const LONGEST_STILL: i64 = FRAME_RATE as i64;
    let mp4 = Mp4::new(&job.path, format, audio)?;
    shared.sound.store(mp4.has_audio(), Relaxed);
    let display = capture::display_bounds(job.screen.id);
    let scale = job.screen.scale * f64::from(format.width) / f64::from(job.area.w);
    let mut effects = PointerEffects::new(scale, job.effect);
    let mut timeline = AudioTimeline::default();
    let mut last = -1;
    let mut drawn = None;
    let mut next = Instant::now();
    let step = Duration::from_secs(1) / FRAME_RATE as u32;
    // The click on the start button is not part of the video.
    shared.clicks.lock().unwrap().clear();
    let mut stopping = false;
    while !stopping {
        match messages.recv_timeout(next.saturating_duration_since(Instant::now())) {
            Ok(Message::Audio(samples, end)) => {
                let frames = (samples.len() / AudioTimeline::CHANNELS) as i64;
                let start = AudioTimeline::frames(end) - frames;
                let (silence, skip) = timeline.add(start.max(0), frames);
                let rest = frames - skip;
                mp4.audio(None, silence as usize, timeline.position - rest - silence);
                mp4.audio(
                    Some(&samples[skip as usize * AudioTimeline::CHANNELS..]),
                    rest as usize,
                    timeline.position - rest,
                );
                continue;
            }
            Ok(Message::Failed(error)) => return Err(error),
            Ok(Message::Stop) | Err(RecvTimeoutError::Disconnected) => stopping = true,
            Err(RecvTimeoutError::Timeout) => {}
        }
        next = (next + step).max(Instant::now());
        // Also covers a stop message that did not fit into the channel.
        stopping |= shared.stopping.load(Relaxed);
        let (Some(frame), number) = ({
            let f = shared.frame.lock().unwrap();
            (f.0.as_ref().map(|f| Frame(f.0.clone())), f.1)
        }) else {
            continue;
        };
        let paused = shared.paused.load(Relaxed);
        if last < 0 && !paused && !stopping {
            shared.run_clock(true);
        }
        let now = shared.elapsed();
        effects.set_effect(*shared.effect.lock().unwrap());
        for (x, y, right) in std::mem::take(&mut *shared.clicks.lock().unwrap()) {
            if !paused {
                effects.click(in_video((x, y), job, display, format), right, now);
            }
        }
        if paused && !stopping {
            continue;
        }
        if mp4.has_audio() {
            let silence = timeline.fill_gap(AudioTimeline::frames(now));
            mp4.audio(None, silence as usize, timeline.position - silence);
        }
        // The very first picture belongs to the beginning.
        let index = if last < 0 { 0 } else { (now * f64::from(FRAME_RATE)) as i64 };
        if index <= last {
            continue;
        }
        let at = in_video(capture::pointer(), job, display, format);
        let near = |v: i32, size: i32| (-200..size + 200).contains(&v);
        let pointer = (near(at.0, format.width) && near(at.1, format.height)).then_some(at);
        let down = |b| CGEventSource::button_state(CGEventSourceStateID::CombinedSessionState, b);
        let held = if down(CGMouseButton::Left) {
            Some(LEFT_COLOR)
        } else {
            down(CGMouseButton::Right).then_some(RIGHT_COLOR)
        };
        let visible = effects.is_visible(pointer);
        let look = (number, visible.then_some((pointer, held)));
        if drawn == Some(look) && !effects.is_animating() && index - last < LONGEST_STILL && !stopping {
            continue;
        }
        if !mp4.is_ready() {
            if let Some(error) = mp4.error() {
                return Err(error);
            }
            diagnostics::dropped_frame();
            continue;
        }
        let written = autoreleasepool(|_| {
            if !visible {
                return mp4.frame(&frame.0, index);
            }
            mp4.changed_frame(&frame.0, index, |pixels, stride| {
                let size = (format.width as usize, format.height as usize, stride);
                effects.draw(pixels, size, pointer, held, now);
            })
        });
        if written {
            diagnostics::encoded_frame();
            (last, drawn) = (index, Some(look));
        }
    }
    if last < 0 {
        return Err("No picture arrived.".into());
    }
    let end = last + 1;
    let silence = timeline.fill_to(AudioTimeline::frames(end as f64 / f64::from(FRAME_RATE)));
    mp4.audio(None, silence as usize, timeline.position - silence);
    Ok((mp4, end))
}
