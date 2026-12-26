//! Counters for the developer performance panel. While the panel is closed, recording is one relaxed atomic load.
use minimalad_core::{time, RingBuffer};
use serde::Serialize;
use std::{
    alloc::{GlobalAlloc, Layout, System},
    fmt::Write,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering::Relaxed},
        Mutex,
    },
    time::Instant,
};

static ENABLED: AtomicBool = AtomicBool::new(false);
static ALLOCATIONS: AtomicU64 = AtomicU64::new(0);
static ALLOCATED: AtomicU64 = AtomicU64::new(0);
static DROPPED: AtomicU64 = AtomicU64::new(0);
static ENCODED: AtomicU64 = AtomicU64::new(0);
static SCANNED: AtomicU64 = AtomicU64::new(0);
static TIMES: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
static FRAMES: Mutex<Option<RingBuffer<(f64, f32)>>> = Mutex::new(None);

/// The system allocator plus counters that only run while the performance panel is open.
pub struct CountingAllocator;

// SAFETY: every call is forwarded unchanged to `System`; the counters do not allocate.
unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if ENABLED.load(Relaxed) {
            ALLOCATIONS.fetch_add(1, Relaxed);
            ALLOCATED.fetch_add(layout.size() as u64, Relaxed);
        }
        // SAFETY: the caller upholds `GlobalAlloc::alloc`'s contract, which is the same.
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: `ptr` came from `System` in `alloc` or `realloc` with this layout.
        unsafe { System.dealloc(ptr, layout) }
    }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        // SAFETY: as for `dealloc`.
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[derive(Clone, Copy)]
pub enum Task {
    Screenshot,
    Ocr,
    Render,
}

pub fn enabled() -> bool {
    ENABLED.load(Relaxed)
}

pub fn set_enabled(on: bool) {
    *FRAMES.lock().unwrap() = on.then(|| RingBuffer::new(600));
    for counter in [&ALLOCATIONS, &ALLOCATED, &DROPPED, &ENCODED, &SCANNED].into_iter().chain(&TIMES) {
        counter.store(0, Relaxed);
    }
    ENABLED.store(on, Relaxed);
}

/// Runs `work` and remembers how long it took. The last screenshot and OCR times are always kept.
pub fn timed<R>(task: Task, work: impl FnOnce() -> R) -> R {
    let start = Instant::now();
    let result = work();
    record(task, start.elapsed().as_secs_f64());
    result
}

pub fn record(task: Task, seconds: f64) {
    TIMES[task as usize].store((seconds * 1e6) as u64, Relaxed);
}

/// Call once per frame that was drawn.
pub fn frame(render_seconds: f64) {
    if enabled() {
        record(Task::Render, render_seconds);
        if let Some(frames) = FRAMES.lock().unwrap().as_mut() {
            frames.push((time::now(), render_seconds as f32 * 1000.0));
        }
    }
}

pub fn encoded_frame() {
    ENCODED.fetch_add(1, Relaxed);
}
pub fn dropped_frame() {
    DROPPED.fetch_add(1, Relaxed);
}
pub fn scanned(files: u64) {
    SCANNED.fetch_add(files, Relaxed);
}

/// What the operating system knows about this process.
#[derive(Clone, Copy, Default, Debug)]
pub struct ProcessUsage {
    pub cpu_seconds: f64,
    pub resident: u64,
    pub footprint: u64,
    pub peak_footprint: u64,
    pub threads: u32,
    pub disk_read: u64,
    pub disk_written: u64,
}

macro_rules! diag {
    ($($field:ident : $label:literal, $unit:literal;)*) => {
        #[derive(Clone, Copy, Default, Debug, Serialize)]
        pub struct DiagSample { pub timestamp: f64, $(pub $field: f32),* }
        pub const METRICS: &[(&str, &str, fn(&DiagSample) -> f32)] = &[$(($label, $unit, |s| s.$field)),*];
    };
}
diag! {
    cpu: "Process CPU", "%";
    resident_mb: "Resident Memory", "MB";
    footprint_mb: "Physical Footprint", "MB";
    peak_mb: "Peak Memory", "MB";
    gpu: "GPU (system)", "%";
    fps: "FPS", "";
    frame_ms: "Frame Time", "ms";
    p95_ms: "P95 Frame Time", "ms";
    p99_ms: "P99 Frame Time", "ms";
    latency_ms: "UI Thread Latency", "ms";
    threads: "Active Threads", "";
    alloc_per_sec: "Allocations", "/s";
    alloc_kb_per_sec: "Allocation Rate", "KB/s";
    render_ms: "Render Time", "ms";
    disk_kbps: "Disk I/O", "KB/s";
    net_kbps: "Network I/O (system)", "KB/s";
    screenshot_ms: "Screenshot Processing", "ms";
    ocr_ms: "OCR Processing", "ms";
    scan_files_per_sec: "Disk Scan Speed", "files/s";
    encode_fps: "Video Encoding", "fps";
    dropped_frames: "Dropped Frames", "";
}

pub struct Diagnostics {
    pub samples: RingBuffer<DiagSample>,
    last: Option<(f64, ProcessUsage)>,
}

impl Default for Diagnostics {
    fn default() -> Self {
        Self { samples: RingBuffer::new(600), last: None }
    }
}

fn percentile(sorted: &[f32], p: f64) -> f32 {
    sorted.get(((sorted.len() as f64 * p) as usize).min(sorted.len().saturating_sub(1))).copied().unwrap_or(0.0)
}

impl Diagnostics {
    pub fn sample(&mut self, usage: ProcessUsage, latency: f64, gpu: Option<f64>, net_bps: f64) -> DiagSample {
        let now = time::now();
        const MB: f64 = 1024.0 * 1024.0;
        let (then, before) = self.last.replace((now, usage)).unwrap_or((now - 1.0, usage));
        let dt = (now - then).max(0.05);
        let rate = |counter: &AtomicU64| (counter.swap(0, Relaxed) as f64 / dt) as f32;
        let ms = |task: Task| TIMES[task as usize].load(Relaxed) as f32 / 1000.0;

        let mut times: Vec<f32> = Vec::new();
        let mut fps = 0.0;
        if let Some(frames) = FRAMES.lock().unwrap().as_ref() {
            fps = frames.iter().filter(|(t, _)| *t > then).count() as f64 / dt;
            times = frames.iter().map(|(_, ms)| ms).collect();
        }
        let frame_ms = times.last().copied().unwrap_or(0.0);
        times.sort_by(f32::total_cmp);

        let io = (usage.disk_read + usage.disk_written).saturating_sub(before.disk_read + before.disk_written);
        let sample = DiagSample {
            timestamp: now,
            cpu: ((usage.cpu_seconds - before.cpu_seconds) / dt * 100.0) as f32,
            resident_mb: (usage.resident as f64 / MB) as f32,
            footprint_mb: (usage.footprint as f64 / MB) as f32,
            peak_mb: (usage.peak_footprint as f64 / MB) as f32,
            gpu: gpu.unwrap_or(-1.0) as f32,
            fps: fps as f32,
            frame_ms,
            p95_ms: percentile(&times, 0.95),
            p99_ms: percentile(&times, 0.99),
            latency_ms: (latency * 1000.0) as f32,
            threads: usage.threads as f32,
            alloc_per_sec: rate(&ALLOCATIONS),
            alloc_kb_per_sec: rate(&ALLOCATED) / 1024.0,
            render_ms: ms(Task::Render),
            disk_kbps: (io as f64 / dt / 1024.0) as f32,
            net_kbps: (net_bps / 1024.0) as f32,
            screenshot_ms: ms(Task::Screenshot),
            ocr_ms: ms(Task::Ocr),
            scan_files_per_sec: rate(&SCANNED),
            encode_fps: rate(&ENCODED),
            dropped_frames: DROPPED.load(Relaxed) as f32,
        };
        self.samples.push(sample);
        sample
    }

    /// Average and peak of a metric over the kept samples.
    pub fn summary(&self, value: fn(&DiagSample) -> f32) -> (f32, f32) {
        let (sum, peak, n) =
            self.samples.iter().fold((0.0, 0.0f32, 0), |(s, p, n), x| (s + value(&x), p.max(value(&x)), n + 1));
        (sum / n.max(1) as f32, peak)
    }

    pub fn csv(&self) -> String {
        let mut out = String::from("TimestampUtc");
        for (label, unit, _) in METRICS {
            write!(out, ",{label}{}", if unit.is_empty() { String::new() } else { format!(" ({unit})") }).unwrap();
        }
        out.push('\n');
        for s in self.samples.iter() {
            out.push_str(&time::iso8601(s.timestamp, true));
            for (_, _, value) in METRICS {
                write!(out, ",{:.2}", value(&s)).unwrap();
            }
            out.push('\n');
        }
        out
    }

    pub fn json(&self) -> String {
        serde_json::to_string_pretty(&self.samples.iter().collect::<Vec<_>>()).unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn samples_rates_and_exports() {
        set_enabled(true);
        (1..=100).for_each(|i| frame(f64::from(i) / 1000.0));
        let mut d = Diagnostics::default();
        let usage = ProcessUsage { footprint: 10 << 20, threads: 4, ..Default::default() };
        let s = d.sample(usage, 0.001, None, 0.0);
        assert_eq!((s.footprint_mb, s.threads, s.gpu), (10.0, 4.0, -1.0));
        assert!((s.p95_ms - 96.0).abs() < 1.1 && (s.p99_ms - 100.0).abs() < 1.1, "{} {}", s.p95_ms, s.p99_ms);
        assert_eq!(d.csv().lines().count(), 2);
        assert!(serde_json::from_str::<serde_json::Value>(&d.json()).unwrap()[0]["threads"] == 4.0);
        set_enabled(false);
        frame(1.0);
        assert!(FRAMES.lock().unwrap().is_none());
    }
}
