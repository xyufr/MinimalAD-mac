//! User settings. The JSON layout is the one of the Swift version, so both can read the same file;
//! settings that only this version knows are extra keys that the Swift version ignores.
use minimalad_core::{Hotkey, Lang};
use serde::{Deserialize, Deserializer, Serialize};
use std::{
    collections::BTreeMap,
    fs, io,
    path::{Path, PathBuf},
};

/// An unknown or malformed value falls back to its default instead of discarding the whole file.
fn lenient<'de, D: Deserializer<'de>, T: Default + serde::de::DeserializeOwned>(d: D) -> Result<T, D::Error> {
    let value = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(value).unwrap_or_default())
}

macro_rules! choice {
    ($(#[$m:meta])* $name:ident { $($(#[$vm:meta])* $v:ident),* }) => {
        $(#[$m])*
        #[derive(Clone, Copy, PartialEq, Eq, Debug, Default, Serialize, Deserialize)]
        pub enum $name { $($(#[$vm])* $v),* }
        impl $name { pub const ALL: &'static [Self] = &[$(Self::$v),*]; }
    };
}

choice!(Metric {
    #[default]
    Cpu,
    Ram,
    Gpu,
    Ssd,
    Net,
    App
});
choice!(DisplayMode {
    Compact,
    #[default]
    Standard,
    Graph
});
choice!(Placement {
    #[default]
    MenuBar,
    FloatingDocked,
    IconOnly
});
choice!(FlyoutTheme {
    #[default]
    Auto,
    Light,
    Dark
});
choice!(Theme {
    #[default]
    Light,
    Sunny,
    Dark
});
choice!(
    /// How a video highlights the mouse.
    MouseEffect {
        #[default]
        Colors,
        Lens,
        None
    }
);

impl MouseEffect {
    pub fn next(self) -> Self {
        match self {
            Self::Colors => Self::Lens,
            Self::Lens => Self::None,
            Self::None => Self::Colors,
        }
    }
}

impl Metric {
    pub fn label(self) -> &'static str {
        ["CPU", "RAM", "GPU", "SSD", "NET", "APP"][self as usize]
    }
}

#[derive(Clone, PartialEq, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct PerformanceConfig {
    pub enabled: bool,
    #[serde(deserialize_with = "lenient")]
    pub placement_mode: Placement,
    #[serde(deserialize_with = "lenient")]
    pub display_mode: DisplayMode,
    #[serde(deserialize_with = "lenient")]
    pub theme_mode: FlyoutTheme,
    pub refresh_interval_ms: i64,
    pub metric_order: Vec<Metric>,
    pub enabled_metrics: Vec<Metric>,
    pub font_size: f64,
    pub item_spacing: i64,
    pub color_low: String,
    pub color_medium: String,
    pub color_high: String,
    pub color_critical: String,
    pub cpu_alert_enabled: bool,
    pub cpu_alert_threshold: f64,
    pub cpu_alert_duration_seconds: i64,
    pub cpu_alert_cooldown_seconds: i64,
    pub history_retention_hours: i64,
    pub launch_at_login: bool,
    #[serde(rename = "floatingX", skip_serializing_if = "Option::is_none")]
    pub floating_x: Option<f64>,
    #[serde(rename = "floatingY", skip_serializing_if = "Option::is_none")]
    pub floating_y: Option<f64>,
}

pub const DEFAULT_COLORS: [&str; 4] = ["#10B981", "#EAB308", "#F97316", "#EF4444"];

impl Default for PerformanceConfig {
    fn default() -> Self {
        use Metric::*;
        let [low, medium, high, critical] = DEFAULT_COLORS.map(String::from);
        Self {
            enabled: true,
            placement_mode: Placement::MenuBar,
            display_mode: DisplayMode::Standard,
            theme_mode: FlyoutTheme::Auto,
            refresh_interval_ms: 1000,
            metric_order: vec![Cpu, Ram, Net, Gpu, Ssd, App],
            enabled_metrics: vec![Cpu, Ram, Net],
            font_size: 11.0,
            item_spacing: 10,
            color_low: low,
            color_medium: medium,
            color_high: high,
            color_critical: critical,
            cpu_alert_enabled: true,
            cpu_alert_threshold: 85.0,
            cpu_alert_duration_seconds: 10,
            cpu_alert_cooldown_seconds: 120,
            history_retention_hours: 24,
            launch_at_login: false,
            floating_x: None,
            floating_y: None,
        }
    }
}

impl PerformanceConfig {
    pub fn normalize(&mut self) {
        self.refresh_interval_ms = match self.refresh_interval_ms {
            0..=500 => 500,
            501..=1500 => 1000,
            1501..=3500 => 2000,
            _ => 5000,
        };
        self.history_retention_hours = match self.history_retention_hours {
            0..=1 => 1,
            2..=6 => 6,
            7..=12 => 12,
            _ => 24,
        };
        self.font_size = self.font_size.clamp(8.0, 16.0);
        self.item_spacing = self.item_spacing.clamp(2, 28);
        self.cpu_alert_threshold = self.cpu_alert_threshold.clamp(10.0, 100.0);
        self.cpu_alert_duration_seconds = self.cpu_alert_duration_seconds.clamp(1, 600);
        self.cpu_alert_cooldown_seconds = self.cpu_alert_cooldown_seconds.clamp(10, 3600);
        let colors = [&mut self.color_low, &mut self.color_medium, &mut self.color_high, &mut self.color_critical];
        for (color, fallback) in colors.into_iter().zip(DEFAULT_COLORS) {
            *color = normalize_hex(color).unwrap_or_else(|| fallback.into());
        }
        let mut order = Vec::with_capacity(6);
        for m in self.metric_order.iter().chain(Metric::ALL) {
            if !order.contains(m) {
                order.push(*m);
            }
        }
        self.metric_order = order;
        let mut enabled = Vec::with_capacity(6);
        for m in &self.enabled_metrics {
            if !enabled.contains(m) {
                enabled.push(*m);
            }
        }
        self.enabled_metrics = enabled;
    }

    /// Visible metrics in display order.
    pub fn visible_metrics(&self) -> impl Iterator<Item = Metric> + Clone + '_ {
        self.metric_order.iter().copied().filter(|m| self.enabled_metrics.contains(m))
    }

    pub fn shows(&self, metric: Metric) -> bool {
        self.enabled_metrics.contains(&metric)
    }

    /// Green below 50 %, yellow below 70 %, orange below 90 %, else red.
    pub fn color_for(&self, percent: f64) -> &str {
        match percent {
            p if p >= 90.0 => &self.color_critical,
            p if p >= 70.0 => &self.color_high,
            p if p >= 50.0 => &self.color_medium,
            _ => &self.color_low,
        }
    }
}

fn normalize_hex(text: &str) -> Option<String> {
    let hex = text.trim();
    let hex = hex.strip_prefix('#').unwrap_or(hex);
    (hex.len() == 6 && hex.bytes().all(|b| b.is_ascii_hexdigit())).then(|| format!("#{}", hex.to_ascii_uppercase()))
}

/// The annotation options the user chose, kept for the next screenshot. Anything absent keeps its default.
#[derive(Clone, PartialEq, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ToolChoices {
    /// 0 to 2 (small, medium, large), keyed by tool name.
    #[serde(deserialize_with = "lenient")]
    pub sizes: BTreeMap<String, i64>,
    /// `#RRGGBB`, keyed by tool name.
    #[serde(deserialize_with = "lenient")]
    pub colors: BTreeMap<String, String>,
    #[serde(deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub shape_kind: Option<i64>,
    #[serde(deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub line_kind: Option<i64>,
    #[serde(deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub mosaic_kind: Option<i64>,
    #[serde(deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub mosaic_strength: Option<i64>,
}

impl ToolChoices {
    pub fn normalize(&mut self) {
        self.sizes.retain(|_, v| (0..=2).contains(v));
        self.colors.retain(|_, v| {
            let valid = v.starts_with('#').then(|| normalize_hex(v)).flatten();
            let keep = valid.is_some();
            *v = valid.unwrap_or_default();
            keep
        });
        for (value, count) in [
            (&mut self.shape_kind, 2),
            (&mut self.line_kind, 3),
            (&mut self.mosaic_kind, 7),
            (&mut self.mosaic_strength, 3),
        ] {
            *value = value.filter(|v| (0..count).contains(v));
        }
    }
}

#[derive(Clone, PartialEq, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct AppConfig {
    pub performance: PerformanceConfig,
    #[serde(deserialize_with = "lenient")]
    pub theme: Theme,
    pub theme_follows_system: bool,
    #[serde(deserialize_with = "lenient")]
    pub language: Lang,
    pub language_follows_system: bool,
    pub screenshot_hotkey: Hotkey,
    pub recording_hotkey: Hotkey,
    pub screenshot_select_active_window: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screenshot_save_folder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recording_save_folder: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub recording_mouse_effect: MouseEffect,
    pub screenshot_tool_choices: ToolChoices,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ocr_language: Option<String>,
    pub auto_check_updates: bool,
}

impl Default for AppConfig {
    /// Values for keys that a file lacks. `fresh` is what a new user gets.
    fn default() -> Self {
        Self {
            performance: PerformanceConfig::default(),
            theme: Theme::Light,
            theme_follows_system: false,
            language: Lang::Zh,
            language_follows_system: false,
            screenshot_hotkey: Hotkey::SCREENSHOT,
            recording_hotkey: Hotkey::RECORDING,
            screenshot_select_active_window: true,
            screenshot_save_folder: None,
            recording_save_folder: None,
            recording_mouse_effect: MouseEffect::Colors,
            screenshot_tool_choices: ToolChoices::default(),
            ocr_language: None,
            auto_check_updates: true,
        }
    }
}

impl AppConfig {
    /// First launch: follow the system's appearance and language until the user picks something.
    pub fn fresh() -> Self {
        Self { theme_follows_system: true, language_follows_system: true, language: Lang::En, ..Self::default() }
    }

    pub fn normalize(&mut self) {
        self.performance.normalize();
        self.screenshot_tool_choices.normalize();
        if !self.screenshot_hotkey.is_allowed() {
            self.screenshot_hotkey = Hotkey::SCREENSHOT;
        }
        if !self.recording_hotkey.is_allowed() {
            self.recording_hotkey = Hotkey::RECORDING;
        }
        if self.recording_hotkey == self.screenshot_hotkey {
            self.recording_hotkey =
                if self.screenshot_hotkey == Hotkey::RECORDING { Hotkey::CTRL_F1 } else { Hotkey::RECORDING };
        }
        for folder in [&mut self.screenshot_save_folder, &mut self.recording_save_folder] {
            *folder = folder.take().and_then(|f| save_folder::for_storage(&f));
        }
    }
}

pub fn home() -> PathBuf {
    std::env::var_os("HOME").map_or_else(|| "/".into(), PathBuf::from)
}

pub struct ConfigStore {
    dir: PathBuf,
}

impl Default for ConfigStore {
    /// `~/Library/Application Support/MinimalAD`, or `$MINIMALAD_CONFIG_DIR` for tests and development.
    fn default() -> Self {
        let dir = std::env::var_os("MINIMALAD_CONFIG_DIR")
            .map_or_else(|| home().join("Library/Application Support/MinimalAD"), PathBuf::from);
        Self { dir }
    }
}

impl ConfigStore {
    pub fn at(dir: impl Into<PathBuf>) -> Self {
        Self { dir: dir.into() }
    }

    pub fn config_path(&self) -> PathBuf {
        self.dir.join("config.json")
    }

    pub fn spike_log_path(&self) -> PathBuf {
        self.dir.join("cpu-spikes.jsonl")
    }

    pub fn load(&self) -> AppConfig {
        let mut config = match fs::read(self.config_path()) {
            Err(_) => AppConfig::fresh(),
            Ok(data) => serde_json::from_slice(&data).unwrap_or_else(|_| {
                // Keep an unreadable file for the user instead of overwriting it with the next change.
                let _ = fs::copy(self.config_path(), self.dir.join("config.unreadable.json"));
                AppConfig::fresh()
            }),
        };
        config.normalize();
        config
    }

    pub fn save(&self, config: &AppConfig) -> io::Result<()> {
        let mut copy = config.clone();
        copy.normalize();
        fs::create_dir_all(&self.dir)?;
        write_atomic(&self.config_path(), &serde_json::to_vec_pretty(&copy)?)
    }
}

/// Writes next to the target and renames, so a crash never leaves half a file.
pub fn write_atomic(path: &Path, data: &[u8]) -> io::Result<()> {
    let mut name = path.file_name().unwrap_or_default().to_os_string();
    name.push(format!(".{}.tmp", std::process::id()));
    let temp = path.with_file_name(name);
    fs::write(&temp, data).and_then(|()| fs::rename(&temp, path)).inspect_err(|_| {
        let _ = fs::remove_file(&temp);
    })
}

/// Save folders for screenshots and recordings. They fall back to the Desktop when unset or missing.
pub mod save_folder {
    use super::*;

    pub fn desktop() -> PathBuf {
        home().join("Desktop")
    }

    /// The chosen folder for display, even if it is currently missing.
    pub fn chosen(configured: Option<&str>) -> PathBuf {
        configured.map(str::trim).filter(|s| !s.is_empty()).map_or_else(desktop, PathBuf::from)
    }

    /// The folder to use right now.
    pub fn current(configured: Option<&str>) -> PathBuf {
        Some(chosen(configured)).filter(|p| p.is_dir()).unwrap_or_else(desktop)
    }

    /// `None` for the Desktop, so that the setting keeps following it.
    pub fn for_storage(path: &str) -> Option<String> {
        let clean: PathBuf = Path::new(path.trim()).components().collect();
        (!clean.as_os_str().is_empty() && clean != desktop()).then(|| clean.to_string_lossy().into_owned())
    }

    pub fn is_writable(dir: &Path) -> bool {
        let probe = dir.join(format!(".MinimalAD_{}.tmp", std::process::id()));
        let created = dir.is_dir() && fs::OpenOptions::new().write(true).create_new(true).open(&probe).is_ok();
        if created {
            let _ = fs::remove_file(probe);
        }
        created
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("minimalad-config-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn performance_defaults_and_normalization() {
        let mut c = PerformanceConfig::default();
        assert_eq!(c.visible_metrics().collect::<Vec<_>>(), [Metric::Cpu, Metric::Ram, Metric::Net]);
        c.refresh_interval_ms = 250;
        c.history_retention_hours = 99;
        c.color_low = "invalid".into();
        c.color_high = "abcdef".into();
        c.metric_order = vec![Metric::App, Metric::App];
        c.normalize();
        assert_eq!((c.refresh_interval_ms, c.history_retention_hours), (500, 24));
        assert_eq!((c.color_low.as_str(), c.color_high.as_str()), ("#10B981", "#ABCDEF"));
        assert_eq!(c.metric_order.len(), 6);
        assert_eq!(c.metric_order[0], Metric::App);
    }

    #[test]
    fn color_thresholds() {
        let c = PerformanceConfig::default();
        for (p, i) in [(0.0, 0), (49.9, 0), (50.0, 1), (69.9, 1), (70.0, 2), (89.9, 2), (90.0, 3), (100.0, 3)] {
            assert_eq!(c.color_for(p), DEFAULT_COLORS[i], "{p}");
        }
    }

    #[test]
    fn reads_files_of_the_swift_version() {
        // Written by MinimalAD 1.0.11's JSONEncoder.
        let json = r##"{"autoCheckUpdates":false,"language":"fr-FR","performance":{"colorCritical":"#EF4444",
            "displayMode":"Graph","enabled":true,"enabledMetrics":["Cpu","Gpu"],"floatingX":12.5,"fontSize":12,
            "itemSpacing":4,"metricOrder":["Gpu","Cpu"],"placementMode":"FloatingDocked","themeMode":"Dark"},
            "recordingHotkey":{"carbonModifiers":4096,"keyCode":122},"recordingMouseEffect":"Lens",
            "screenshotHotkey":{"carbonModifiers":0,"keyCode":122},"theme":"Sunny",
            "screenshotToolChoices":{"colors":{"Shape":"#1A82FF"},"mosaicKind":4,"sizes":{"Shape":2}}}"##;
        let mut c: AppConfig = serde_json::from_str(json).unwrap();
        c.normalize();
        assert_eq!((c.theme, c.language, c.auto_check_updates), (Theme::Sunny, Lang::Fr, false));
        assert!(!c.theme_follows_system && !c.language_follows_system);
        assert_eq!(c.performance.placement_mode, Placement::FloatingDocked);
        assert_eq!(c.performance.floating_x, Some(12.5));
        assert_eq!(c.performance.visible_metrics().collect::<Vec<_>>(), [Metric::Gpu, Metric::Cpu]);
        assert_eq!(c.recording_hotkey, Hotkey::CTRL_F1);
        assert_eq!(c.recording_mouse_effect, MouseEffect::Lens);
        assert_eq!(c.screenshot_tool_choices.mosaic_kind, Some(4));
    }

    #[test]
    fn one_bad_value_does_not_reset_the_rest() {
        let c: AppConfig = serde_json::from_str(r#"{"theme":"Neon","language":"en-US"}"#).unwrap();
        assert_eq!((c.theme, c.language), (Theme::Light, Lang::En));
    }

    #[test]
    fn equal_hotkeys_are_separated() {
        let mut c = AppConfig { recording_hotkey: Hotkey::SCREENSHOT, ..Default::default() };
        c.normalize();
        assert_ne!(c.recording_hotkey, c.screenshot_hotkey);
        c = AppConfig { screenshot_hotkey: Hotkey::RECORDING, ..Default::default() };
        c.normalize();
        assert_eq!(c.recording_hotkey, Hotkey::CTRL_F1);
    }

    #[test]
    fn tool_choices_are_sanitized() {
        let mut t: ToolChoices = serde_json::from_str(
            r##"{"sizes":{"Shape":2,"Pencil":99,"Text":-1},"colors":{"Shape":"#1a82ff","Line":"no","Pencil":"#FFF"},
            "shapeKind":1,"lineKind":5,"mosaicKind":4,"mosaicStrength":2}"##,
        )
        .unwrap();
        t.normalize();
        assert_eq!(t.sizes.into_iter().collect::<Vec<_>>(), [("Shape".to_string(), 2)]);
        assert_eq!(t.colors.into_iter().collect::<Vec<_>>(), [("Shape".to_string(), "#1A82FF".to_string())]);
        assert_eq!((t.shape_kind, t.line_kind, t.mosaic_kind, t.mosaic_strength), (Some(1), None, Some(4), Some(2)));
    }

    #[test]
    fn store_round_trip_and_unreadable_backup() {
        let dir = temp("store");
        let store = ConfigStore::at(&dir);
        assert!(store.load().theme_follows_system);
        let mut c = AppConfig { theme: Theme::Sunny, screenshot_hotkey: Hotkey::F1, ..AppConfig::fresh() };
        c.performance.display_mode = DisplayMode::Graph;
        store.save(&c).unwrap();
        assert_eq!(store.load(), c);
        fs::write(store.config_path(), "{broken").unwrap();
        assert_eq!(store.load().theme, Theme::Light);
        assert!(dir.join("config.unreadable.json").exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn save_folder_falls_back_to_desktop() {
        let dir = temp("folder");
        assert!(save_folder::is_writable(&dir));
        assert_eq!(save_folder::current(dir.to_str()), dir);
        let missing = dir.join("missing");
        assert!(!save_folder::is_writable(&missing));
        assert_eq!(save_folder::current(missing.to_str()), save_folder::desktop());
        assert_eq!(save_folder::for_storage(save_folder::desktop().to_str().unwrap()), None);
        assert_eq!(save_folder::for_storage("  "), None);
        fs::remove_dir_all(dir).unwrap();
    }
}
