//! Everything the pages show, and every change a click can make.
use minimalad_config::{AppConfig, DisplayMode, FlyoutTheme, Metric, Placement, Theme};
use minimalad_core::{hotkey, Hotkey, Lang, K};
use minimalad_monitor::{diagnostics::Diagnostics, HistoryPoint, HistoryStore, Snapshot, SpikeIncident, TimeRange};
use minimalad_platform_macos::permission::Permission;
use minimalad_ui::{theme, Tokens};
use minimalad_updater::Release;

/// ⌃⌥⌘P
pub const DIAGNOSTICS_HOTKEY: Hotkey = Hotkey { key: 35, mods: hotkey::CONTROL | hotkey::OPTION | hotkey::CMD };

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum TopBy {
    #[default]
    Cpu,
    Memory,
    Disk,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Tab {
    #[default]
    Performance,
    Capture,
    Disk,
    Cleanup,
    Startup,
}

/// The global shortcuts, with the numbers they are registered under.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Slot {
    Screenshot = 1,
    Recording = 2,
    Diagnostics = 4,
}

#[derive(Clone, PartialEq, Debug, Default)]
pub enum Update {
    #[default]
    Unknown,
    Checking,
    Latest,
    Available(Release),
    /// Percent done, and the release.
    Downloading(u8, Release),
    Installing,
    Failed(String),
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Folder {
    Screenshots,
    Recordings,
}

#[derive(Clone, PartialEq, Debug)]
pub enum Action {
    Tab(Tab),
    LoginItem(bool),
    AutoUpdate(bool),
    CheckUpdate,
    OpenRelease,
    CancelUpdate,
    PickColor(usize),
    Color(usize, String),
    ExportHistory,
    Diagnostics,
    ExportDiagnostics {
        json: bool,
    },
    Disk(crate::disk::Act),
    Clean(crate::cleaning::Act),
    Startup(crate::startup_items::Act),
    Screenshot,
    /// Chooses an area, starts, or stops.
    Record,
    RecordHotkey(Slot),
    SetHotkey(Slot, Hotkey),
    ActiveWindow(bool),
    ChooseFolder(Folder),
    DefaultFolder(Folder),
    AskPermission(Permission),
    PermissionSettings(Permission),
    Range(TimeRange),
    Top(TopBy),
    Pin,
    CloseFlyout,
    ToggleFlyout,
    OpenMain,
    ActivityMonitor,
    Quit,
    SetTheme(Option<Theme>),
    SetLang(Lang),
    Enable(bool),
    Mode(DisplayMode),
    Place(Placement),
    ResetPosition,
    FlyoutTheme(FlyoutTheme),
    Interval(i64),
    Retention(i64),
    ShowMetric(Metric, bool),
    MoveMetric(Metric, i32),
    FontSize(f64),
    Spacing(i64),
    Alert(bool),
    AlertThreshold(f64),
    AlertDuration(i64),
    ClearSpikes,
    RestoreDefaults,
}

pub struct Model {
    pub config: AppConfig,
    /// What the system uses, for the "follow the system" settings.
    pub system_dark: bool,
    pub system_lang: Lang,
    pub snapshot: Option<Snapshot>,
    pub history: HistoryStore,
    pub spikes: Vec<SpikeIncident>,
    pub cpu_brand: String,
    pub cores: usize,
    pub range: TimeRange,
    pub top: TopBy,
    pub pinned: bool,
    pub tab: Tab,
    /// The last thing that happened, shown in the sidebar.
    pub status: String,
    pub update: Update,
    pub login_item: bool,
    /// A video is being written.
    pub recording: bool,
    pub screen_allowed: bool,
    pub accessibility_allowed: bool,
    /// The shortcut that is waiting for a key press.
    pub recording_hotkey: Option<Slot>,
    /// Why the last shortcut was refused.
    pub hotkey_note: Option<(Slot, K)>,
    /// Exists only while the performance panel is open.
    pub diagnostics: Option<Diagnostics>,
    pub disk: crate::disk::State,
    pub clean: crate::cleaning::State,
    pub startup: crate::startup_items::State,
}

impl Model {
    pub fn new(config: AppConfig) -> Self {
        Self {
            history: HistoryStore::new(config.performance.history_retention_hours),
            config,
            system_dark: false,
            system_lang: Lang::En,
            snapshot: None,
            spikes: Vec::new(),
            cpu_brand: String::new(),
            cores: 1,
            range: TimeRange::Seconds60,
            top: TopBy::Cpu,
            pinned: false,
            tab: Tab::default(),
            status: String::new(),
            update: Update::default(),
            login_item: false,
            recording: false,
            screen_allowed: false,
            accessibility_allowed: false,
            recording_hotkey: None,
            hotkey_note: None,
            diagnostics: None,
            disk: Default::default(),
            clean: Default::default(),
            startup: Default::default(),
        }
    }

    pub fn lang(&self) -> Lang {
        if self.config.language_follows_system {
            self.system_lang
        } else {
            self.config.language
        }
    }

    pub fn t(&self, key: K) -> &'static str {
        self.lang().t(key)
    }

    pub fn theme(&self) -> Theme {
        match (self.config.theme_follows_system, self.system_dark) {
            (true, true) => Theme::Dark,
            (true, false) => Theme::Light,
            _ => self.config.theme,
        }
    }

    pub fn tokens(&self) -> &'static Tokens {
        theme::tokens(self.theme())
    }

    pub fn flyout_tokens(&self) -> &'static Tokens {
        match self.config.performance.theme_mode {
            FlyoutTheme::Auto => self.tokens(),
            FlyoutTheme::Light => &theme::LIGHT,
            FlyoutTheme::Dark => &theme::DARK,
        }
    }

    /// Settings changes that are only about what a page shows need not be saved.
    pub fn is_transient(action: &Action) -> bool {
        matches!(action, Action::Range(_) | Action::Top(_) | Action::Pin | Action::Tab(_))
    }

    pub fn hotkey(&self, slot: Slot) -> Hotkey {
        match slot {
            Slot::Screenshot => self.config.screenshot_hotkey,
            Slot::Recording => self.config.recording_hotkey,
            Slot::Diagnostics => DIAGNOSTICS_HOTKEY,
        }
    }

    pub fn points(&self) -> Vec<HistoryPoint> {
        let mut out = Vec::new();
        let now = self.snapshot.as_ref().map_or(0.0, |s| s.timestamp);
        self.history.read(self.range, now, &mut out);
        out
    }

    /// Applies changes of settings. Returns `false` for actions that the shell has to carry out.
    pub fn apply(&mut self, action: &Action) -> bool {
        let perf = &mut self.config.performance;
        match *action {
            Action::Range(r) => self.range = r,
            Action::Top(t) => self.top = t,
            Action::Pin => self.pinned = !self.pinned,
            Action::SetTheme(theme) => {
                self.config.theme_follows_system = theme.is_none();
                self.config.theme = theme.unwrap_or(self.config.theme);
            }
            Action::SetLang(lang) => {
                self.config.language_follows_system = false;
                self.config.language = lang;
            }
            Action::Enable(on) => perf.enabled = on,
            Action::Mode(m) => perf.display_mode = m,
            Action::Place(p) => perf.placement_mode = p,
            Action::ResetPosition => (perf.floating_x, perf.floating_y) = (None, None),
            Action::FlyoutTheme(t) => perf.theme_mode = t,
            Action::Interval(ms) => perf.refresh_interval_ms = ms,
            Action::Retention(hours) => {
                perf.history_retention_hours = hours;
                self.history.set_retention(hours);
            }
            Action::ShowMetric(m, true) => perf.enabled_metrics.push(m),
            Action::ShowMetric(m, false) => perf.enabled_metrics.retain(|x| *x != m),
            Action::MoveMetric(m, by) => {
                if let Some(i) = perf.metric_order.iter().position(|x| *x == m) {
                    let to = (i as i32 + by).clamp(0, perf.metric_order.len() as i32 - 1) as usize;
                    perf.metric_order.swap(i, to);
                }
            }
            Action::FontSize(v) => perf.font_size = v,
            Action::Spacing(v) => perf.item_spacing = v,
            Action::Alert(on) => perf.cpu_alert_enabled = on,
            Action::AlertThreshold(v) => perf.cpu_alert_threshold = v,
            Action::AlertDuration(v) => perf.cpu_alert_duration_seconds = v,
            Action::Tab(tab) => {
                self.tab = tab;
                self.recording_hotkey = None;
            }
            Action::AutoUpdate(on) => self.config.auto_check_updates = on,
            Action::ActiveWindow(on) => self.config.screenshot_select_active_window = on,
            Action::DefaultFolder(Folder::Screenshots) => self.config.screenshot_save_folder = None,
            Action::DefaultFolder(Folder::Recordings) => self.config.recording_save_folder = None,
            Action::Color(level, ref hex) => {
                *[&mut perf.color_low, &mut perf.color_medium, &mut perf.color_high, &mut perf.color_critical][level] =
                    hex.clone();
            }
            Action::RestoreDefaults => {
                *perf = Default::default();
                self.history.set_retention(perf.history_retention_hours);
            }
            _ => return false,
        }
        self.config.performance.normalize();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_change_and_stay_valid() {
        let mut m = Model::new(AppConfig::fresh());
        assert_eq!((m.theme(), m.lang()), (Theme::Light, Lang::En));
        m.system_dark = true;
        assert_eq!(m.theme(), Theme::Dark);
        assert!(m.apply(&Action::SetTheme(Some(Theme::Sunny))));
        assert_eq!(m.theme(), Theme::Sunny);
        m.apply(&Action::SetTheme(None));
        assert_eq!(m.theme(), Theme::Dark);
        m.apply(&Action::MoveMetric(Metric::Cpu, -1));
        m.apply(&Action::MoveMetric(Metric::Net, -1));
        assert_eq!(m.config.performance.metric_order[..3], [Metric::Cpu, Metric::Net, Metric::Ram]);
        m.apply(&Action::ShowMetric(Metric::Cpu, true));
        assert_eq!(m.config.performance.enabled_metrics.len(), 3, "no duplicates");
        m.apply(&Action::FontSize(99.0));
        assert_eq!(m.config.performance.font_size, 16.0);
        assert!(!m.apply(&Action::Quit));
    }
}
