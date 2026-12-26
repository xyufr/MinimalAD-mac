use crate::ProcessEntry;
use minimalad_config::PerformanceConfig;
use minimalad_core::time;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::{
    fs::{self, OpenOptions},
    io::Write,
    path::PathBuf,
};

const MAX_INCIDENTS: usize = 200;

fn to_iso<S: Serializer>(t: &f64, s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(&time::iso8601(*t, false))
}
fn from_iso<'de, D: Deserializer<'de>>(d: D) -> Result<f64, D::Error> {
    let text = String::deserialize(d)?;
    time::parse_iso8601(&text).ok_or_else(|| serde::de::Error::custom("not an ISO 8601 date"))
}

#[derive(Clone, PartialEq, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpikeIncident {
    #[serde(rename = "startedUtc", serialize_with = "to_iso", deserialize_with = "from_iso")]
    pub started: f64,
    #[serde(rename = "endedUtc", serialize_with = "to_iso", deserialize_with = "from_iso")]
    pub ended: f64,
    pub duration_seconds: f64,
    pub peak_cpu_percent: f64,
    pub avg_cpu_percent: f64,
    pub top_processes: Vec<String>,
    pub correlated_dev_processes: Vec<String>,
}

struct Spike {
    start: f64,
    sum: f64,
    samples: u32,
    peak: f64,
    reported: bool,
}

/// Detects sustained high CPU use and keeps a JSONL log of it (same format as the Swift version).
pub struct SpikeTracker {
    log: Option<PathBuf>,
    incidents: Vec<SpikeIncident>,
    current: Option<Spike>,
    last_alert: f64,
}

impl SpikeTracker {
    pub fn new(log: Option<PathBuf>) -> Self {
        let text = log.as_ref().and_then(|p| fs::read_to_string(p).ok()).unwrap_or_default();
        let mut incidents: Vec<_> = text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
        incidents.drain(..incidents.len().saturating_sub(MAX_INCIDENTS));
        Self { log, incidents, current: None, last_alert: 0.0 }
    }

    pub fn is_high(&self) -> bool {
        self.current.is_some()
    }

    /// Newest first.
    pub fn recent(&self, limit: usize) -> impl Iterator<Item = &SpikeIncident> {
        self.incidents.iter().rev().take(limit)
    }

    pub fn evaluate(
        &mut self,
        now: f64,
        cpu: f64,
        top: &[ProcessEntry],
        config: &PerformanceConfig,
    ) -> Option<SpikeIncident> {
        if !config.cpu_alert_enabled || cpu < config.cpu_alert_threshold {
            self.current = None;
            return None;
        }
        let spike = self.current.get_or_insert(Spike { start: now, sum: 0.0, samples: 0, peak: 0.0, reported: false });
        spike.sum += cpu;
        spike.samples += 1;
        spike.peak = spike.peak.max(cpu);
        let duration = now - spike.start;
        if spike.reported
            || duration < config.cpu_alert_duration_seconds as f64
            || now - self.last_alert < config.cpu_alert_cooldown_seconds as f64
        {
            return None;
        }
        spike.reported = true;
        self.last_alert = now;
        let incident = SpikeIncident {
            started: spike.start,
            ended: now,
            duration_seconds: duration,
            peak_cpu_percent: spike.peak,
            avg_cpu_percent: spike.sum / f64::from(spike.samples),
            top_processes: top.iter().take(5).map(|p| p.name.clone()).collect(),
            correlated_dev_processes: top.iter().filter(|p| p.dev_tool).take(5).map(|p| p.name.clone()).collect(),
        };
        self.incidents.push(incident.clone());
        if self.incidents.len() > MAX_INCIDENTS {
            self.incidents.remove(0);
        }
        self.append(&incident);
        Some(incident)
    }

    fn append(&self, incident: &SpikeIncident) {
        // The log is a convenience; failing to write it must not disturb monitoring.
        let Some(path) = &self.log else { return };
        let Ok(mut line) = serde_json::to_vec(incident) else { return };
        line.push(b'\n');
        let _ = path.parent().map(fs::create_dir_all);
        let _ = OpenOptions::new().create(true).append(true).open(path).and_then(|mut f| f.write_all(&line));
    }

    pub fn clear(&mut self) {
        self.incidents.clear();
        self.current = None;
        if let Some(path) = &self.log {
            let _ = fs::remove_file(path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persists_and_correlates() {
        let log = std::env::temp_dir().join(format!("minimalad-spikes-{}.jsonl", std::process::id()));
        let _ = fs::remove_file(&log);
        let mut tracker = SpikeTracker::new(Some(log.clone()));
        let config = PerformanceConfig { cpu_alert_threshold: 80.0, ..Default::default() };
        let top = [
            ProcessEntry { name: "swift-frontend".into(), dev_tool: true, ..Default::default() },
            ProcessEntry { name: "Finder".into(), ..Default::default() },
        ];
        let fired: Vec<_> = (0..=20)
            .filter_map(|s| {
                let cpu = if s == 5 { 92.5 } else { 85.0 };
                tracker.evaluate(1_700_000_000.0 + f64::from(s), cpu, &top, &config)
            })
            .collect();
        assert_eq!(fired.len(), 1, "one report per spike");
        assert_eq!(fired[0].peak_cpu_percent, 92.5);
        assert!(fired[0].duration_seconds >= 10.0);
        assert_eq!(fired[0].correlated_dev_processes, ["swift-frontend"]);

        let mut reloaded = SpikeTracker::new(Some(log.clone()));
        assert_eq!(reloaded.recent(10).collect::<Vec<_>>(), [&fired[0]]);
        reloaded.clear();
        assert!(!log.exists());
    }
}
