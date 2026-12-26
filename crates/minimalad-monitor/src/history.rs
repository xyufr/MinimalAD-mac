use minimalad_core::{time, RingBuffer};
use std::fmt::Write;

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum TimeRange {
    #[default]
    Seconds60,
    Minutes5,
    Minutes30,
    Hours24,
}

impl TimeRange {
    pub const ALL: [Self; 4] = [Self::Seconds60, Self::Minutes5, Self::Minutes30, Self::Hours24];

    pub fn label(self) -> &'static str {
        ["60s", "5m", "30m", "24h"][self as usize]
    }

    fn seconds(self) -> f64 {
        [60.0, 300.0, 1800.0, 86_400.0][self as usize]
    }
}

#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub struct HistoryPoint {
    pub timestamp: f64,
    pub cpu: f32,
    pub ram: f32,
    /// -1 when not available.
    pub gpu: f32,
    pub app_cpu: f32,
    pub disk_read_mbps: f32,
    pub disk_write_mbps: f32,
    pub net_down_kbps: f32,
    pub net_up_kbps: f32,
}

#[derive(Default)]
struct Bucket {
    count: u32,
    gpu_count: u32,
    max_cpu: f32,
    sum: [f64; 8],
}

impl Bucket {
    fn add(&mut self, p: &HistoryPoint) {
        self.count += 1;
        self.max_cpu = self.max_cpu.max(p.cpu);
        let gpu = p.gpu.max(0.0);
        self.gpu_count += u32::from(p.gpu >= 0.0);
        let values =
            [p.cpu, p.ram, gpu, p.app_cpu, p.disk_read_mbps, p.disk_write_mbps, p.net_down_kbps, p.net_up_kbps];
        for (sum, v) in self.sum.iter_mut().zip(values) {
            *sum += f64::from(v);
        }
    }

    fn flush(&mut self, timestamp: f64) -> HistoryPoint {
        let n = f64::from(self.count.max(1));
        let avg = |i: usize| (self.sum[i] / n) as f32;
        let point = HistoryPoint {
            timestamp,
            cpu: avg(0),
            ram: avg(1),
            gpu: if self.gpu_count > 0 { (self.sum[2] / f64::from(self.gpu_count)) as f32 } else { -1.0 },
            app_cpu: avg(3),
            disk_read_mbps: avg(4),
            disk_write_mbps: avg(5),
            net_down_kbps: avg(6),
            net_up_kbps: avg(7),
        };
        *self = Self::default();
        point
    }
}

/// Three fixed-size ring buffers: every sample, 10 s averages and 60 s averages. About 90 KB in total,
/// however long the app runs.
pub struct HistoryStore {
    samples: RingBuffer<HistoryPoint>,
    tens: RingBuffer<HistoryPoint>,
    minutes: RingBuffer<HistoryPoint>,
    minute_peaks: RingBuffer<f32>,
    ten: Bucket,
    minute: Bucket,
    ten_start: f64,
    minute_start: f64,
    retention_hours: usize,
    /// Sum, count and peak of the finished minutes; only recomputed when a minute ends.
    finished: (f64, u32, f32),
}

impl HistoryStore {
    pub fn new(retention_hours: i64) -> Self {
        Self {
            samples: RingBuffer::new(600),
            tens: RingBuffer::new(180),
            minutes: RingBuffer::new(1440),
            minute_peaks: RingBuffer::new(1440),
            ten: Bucket::default(),
            minute: Bucket::default(),
            ten_start: 0.0,
            minute_start: 0.0,
            retention_hours: retention_hours.clamp(1, 24) as usize,
            finished: (0.0, 0, 0.0),
        }
    }

    pub fn set_retention(&mut self, hours: i64) {
        self.retention_hours = hours.clamp(1, 24) as usize;
        self.recompute();
    }

    pub fn add(&mut self, p: HistoryPoint) {
        self.samples.push(p);
        if self.ten_start == 0.0 {
            self.ten_start = p.timestamp;
            self.minute_start = p.timestamp;
        }
        self.ten.add(&p);
        if p.timestamp - self.ten_start >= 10.0 {
            self.tens.push(self.ten.flush(p.timestamp));
            self.ten_start = p.timestamp;
        }
        self.minute.add(&p);
        if p.timestamp - self.minute_start >= 60.0 {
            self.minute_peaks.push(self.minute.max_cpu);
            self.minutes.push(self.minute.flush(p.timestamp));
            self.minute_start = p.timestamp;
            self.recompute();
        }
    }

    fn recompute(&mut self) {
        let n = self.retention_hours * 60;
        let (sum, count) = self.minutes.recent(n).fold((0.0, 0), |(sum, count), p| (sum + f64::from(p.cpu), count + 1));
        self.finished = (sum, count, self.minute_peaks.recent(n).fold(0.0, f32::max));
    }

    /// Average and peak CPU use over the retention time.
    pub fn cpu_summary(&self) -> (f64, f64) {
        let (mut sum, mut count, mut peak) = self.finished;
        if self.minute.count > 0 {
            sum += self.minute.sum[0] / f64::from(self.minute.count);
            count += 1;
            peak = peak.max(self.minute.max_cpu);
        }
        (sum / f64::from(count.max(1)), f64::from(peak))
    }

    /// Fills `out` (reused by the caller) with the points of a range, oldest first.
    pub fn read(&self, range: TimeRange, now: f64, out: &mut Vec<HistoryPoint>) {
        out.clear();
        let cutoff = now - range.seconds().min(self.retention_hours as f64 * 3600.0);
        let tier = match range {
            TimeRange::Hours24 if self.minutes.len() >= 2 => &self.minutes,
            TimeRange::Hours24 | TimeRange::Minutes30 if self.tens.len() >= 2 => &self.tens,
            _ => &self.samples,
        };
        out.extend(tier.iter().filter(|p| p.timestamp >= cutoff));
    }

    pub fn recent(&self, count: usize) -> impl Iterator<Item = HistoryPoint> + Clone + '_ {
        self.samples.recent(count)
    }

    pub fn csv(&self, range: TimeRange, now: f64) -> String {
        let mut points = Vec::new();
        self.read(range, now, &mut points);
        let mut out = String::with_capacity(points.len() * 90 + 160);
        out.push_str(
            "\u{FEFF}TimestampUtc,CpuPercent,RamPercent,GpuPercent,AppCpuPercent,DiskReadMBps,DiskWriteMBps,NetDownKBps,NetUpKBps\n",
        );
        for p in points {
            let gpu = if p.gpu >= 0.0 { format!("{:.2}", p.gpu) } else { "N/A".into() };
            writeln!(
                out,
                "{},{:.2},{:.2},{gpu},{:.2},{:.2},{:.2},{:.2},{:.2}",
                time::iso8601(p.timestamp, true),
                p.cpu,
                p.ram,
                p.app_cpu,
                p.disk_read_mbps,
                p.disk_write_mbps,
                p.net_down_kbps,
                p.net_up_kbps
            )
            .unwrap();
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn point(t: f64, cpu: f32) -> HistoryPoint {
        HistoryPoint { timestamp: t, cpu, ram: 55.0, gpu: -1.0, disk_read_mbps: 1.5, ..Default::default() }
    }

    #[test]
    fn summary_and_csv() {
        let mut h = HistoryStore::new(24);
        let base = 1_700_000_000.0;
        for i in 0..75 {
            h.add(point(base + f64::from(i), if i == 30 { 88.5 } else { (20 + i % 10) as f32 }));
        }
        let (avg, peak) = h.cpu_summary();
        assert!(avg > 20.0 && avg < 40.0);
        assert!((peak - 88.5).abs() < 0.01);
        let csv = h.csv(TimeRange::Minutes5, base + 75.0);
        let lines: Vec<_> = csv.lines().collect();
        assert_eq!(lines.len(), 76);
        assert!(lines[0].contains("TimestampUtc,CpuPercent,RamPercent,GpuPercent"));
        assert!(lines[1].contains(",N/A,"));
    }

    #[test]
    fn ranges_pick_tiers_and_respect_cutoffs() {
        let mut h = HistoryStore::new(1);
        for i in 0..7200 {
            h.add(point(1000.0 + f64::from(i), 10.0));
        }
        let now = 1000.0 + 7199.0;
        let mut v = Vec::new();
        h.read(TimeRange::Seconds60, now, &mut v);
        assert_eq!(v.len(), 61);
        h.read(TimeRange::Minutes30, now, &mut v);
        assert!((170..=181).contains(&v.len()), "{}", v.len());
        h.read(TimeRange::Hours24, now, &mut v);
        assert!((55..=61).contains(&v.len()), "retention is one hour, got {}", v.len());
        assert!((h.cpu_summary().0 - 10.0).abs() < 0.01);
    }
}
