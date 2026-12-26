//! Telemetry data model, history and CPU spike detection. Platform-neutral: samples come from a collector.
pub mod diagnostics;
mod history;
mod spikes;

pub use history::{HistoryPoint, HistoryStore, TimeRange};
pub use spikes::{SpikeIncident, SpikeTracker};

#[derive(Clone, PartialEq, Debug, Default)]
pub struct ProcessEntry {
    pub pid: i32,
    pub name: String,
    pub cpu: f64,
    pub memory_mb: f64,
    pub disk_bps: f64,
    pub dev_tool: bool,
}

#[derive(Clone, PartialEq, Debug, Default)]
pub struct GpuSample {
    pub name: String,
    pub percent: Option<f64>,
    pub used_mb: Option<f64>,
    pub total_mb: Option<f64>,
}

#[derive(Clone, Debug, Default)]
pub struct Snapshot {
    pub timestamp: f64,
    pub cpu: f64,
    pub cpu_mhz: Option<f64>,
    pub per_core: Vec<f32>,
    pub ram: f64,
    pub ram_used_gb: f64,
    pub ram_total_gb: f64,
    pub gpu: GpuSample,
    pub disk_read_bps: f64,
    pub disk_write_bps: f64,
    pub net_down_bps: f64,
    pub net_up_bps: f64,
    pub app_cpu: f64,
    pub app_memory_mb: f64,
    /// Ranked by CPU, memory and disk. Only filled while a view shows them or CPU use is high.
    pub top_cpu: Vec<ProcessEntry>,
    pub top_memory: Vec<ProcessEntry>,
    pub top_disk: Vec<ProcessEntry>,
}

impl Snapshot {
    pub fn point(&self) -> HistoryPoint {
        const MB: f64 = 1024.0 * 1024.0;
        HistoryPoint {
            timestamp: self.timestamp,
            cpu: self.cpu as f32,
            ram: self.ram as f32,
            gpu: self.gpu.percent.map_or(-1.0, |g| g as f32),
            app_cpu: self.app_cpu as f32,
            disk_read_mbps: (self.disk_read_bps / MB) as f32,
            disk_write_mbps: (self.disk_write_bps / MB) as f32,
            net_down_kbps: (self.net_down_bps / 1024.0) as f32,
            net_up_kbps: (self.net_up_bps / 1024.0) as f32,
        }
    }
}

const DEV_TOOLS: [&str; 48] = [
    "xcode",
    "xcodebuild",
    "swift-frontend",
    "swiftc",
    "swift",
    "clang",
    "clang++",
    "ld",
    "lld",
    "sourcekit-lsp",
    "sourcekitservice",
    "lldb",
    "lldb-rpc-server",
    "cargo",
    "rustc",
    "rust-analyzer",
    "node",
    "npm",
    "pnpm",
    "yarn",
    "bun",
    "deno",
    "dotnet",
    "msbuild",
    "java",
    "javac",
    "gradle",
    "kotlin",
    "go",
    "gopls",
    "python",
    "python3",
    "gcc",
    "g++",
    "cmake",
    "ninja",
    "make",
    "docker",
    "orbstack",
    "code helper",
    "cursor helper",
    "idea",
    "clion",
    "goland",
    "pycharm",
    "webstorm",
    "code",
    "cursor",
];

pub fn is_dev_tool(name: &str) -> bool {
    DEV_TOOLS.iter().any(|t| t.eq_ignore_ascii_case(name))
}

#[cfg(test)]
mod tests {
    #[test]
    fn dev_tools_ignore_case() {
        assert!(super::is_dev_tool("Xcode") && super::is_dev_tool("rustc") && !super::is_dev_tool("Finder"));
    }
}
