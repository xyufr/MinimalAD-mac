//! The main window: a sidebar, and the performance page with live values and settings.
use crate::model::{Action, Model, Tab, Update};
use crate::views::flyout::spike_summary;
use minimalad_config::{DisplayMode, FlyoutTheme, Placement, Theme};
use minimalad_core::{fmt, time, Lang, K};
use minimalad_ui::{chart, theme, Button, Rect, Role, Series, Tone, Ui, Weight};

pub const SIDEBAR: f64 = 196.0;
pub const GAP: f64 = 14.0;

pub fn sidebar(ui: &mut Ui<Action>, m: &Model, (w, h): (f64, f64)) {
    let t = ui.t;
    ui.p.rect(Rect::new(0.0, 0.0, w, h), t.sidebar);
    ui.p.rect(Rect::new(w - 1.0, 0.0, 1.0, h), t.border);
    // Room for the window buttons.
    let mut r = Rect::new(12.0, 52.0, w - 24.0, h - 64.0);
    for (tab, key, symbol) in TABS {
        let row = r.take_top(32.0);
        r.take_top(2.0);
        let on = m.tab == tab;
        let (over, _) = ui.hit(row, Role::Tab, m.t(key), Some(on), Action::Tab(tab));
        let color = if on { t.selected_text } else { t.text };
        if on || over {
            ui.p.fill(row, theme::radius::CONTROL, if on { t.selected } else { t.control.alpha(0.5) });
        }
        let mut inner = row.inset(9.0, 0.0);
        ui.p.symbol(symbol, inner.take_left(18.0), 13.0, Weight::Medium, color);
        inner.take_left(8.0);
        ui.p.text(m.t(key), inner, theme::strong(), color, 0.0);
    }
    let status = if m.status.is_empty() { m.t(K::FooterReady) } else { &m.status };
    r.take_top(10.0);
    ui.paragraph(r.x + 2.0, r.y, r.w - 4.0, status, theme::caption(), t.text2);
    updates(ui, m, Rect::new(12.0, h - 214.0, w - 24.0, 60.0));

    let mut b = Rect::new(12.0, h - 142.0, w - 24.0, 130.0);
    ui.p.text(m.t(K::SettingLanguage), b.take_top(18.0), theme::caption(), t.text2, 0.0);
    let lang = m.lang();
    ui.segments(b.take_top(26.0), Lang::ALL.map(|l| (l.short_code(), l == lang, Action::SetLang(l))));
    b.take_top(8.0);
    ui.p.text(m.t(K::SettingTheme), b.take_top(18.0), theme::caption(), t.text2, 0.0);
    let follows = m.config.theme_follows_system;
    let choice = |theme, key| (m.t(key), !follows && m.config.theme == theme, Action::SetTheme(Some(theme)));
    ui.segments(
        b.take_top(26.0),
        [choice(Theme::Light, K::ThemeLight), choice(Theme::Sunny, K::ThemeSunny), choice(Theme::Dark, K::ThemeDark)],
    );
    b.take_top(4.0);
    let style = Button { text: m.t(K::ThemeSystem), on: follows, tone: Tone::Quiet, ..Default::default() };
    ui.button(b.take_top(24.0), style, Action::SetTheme(None));
}

const TABS: [(Tab, K, &str); 5] = [
    (Tab::Performance, K::TabPerfMonitor, "gauge.with.dots.needle.33percent"),
    (Tab::Capture, K::TabScreenshot, "camera.viewfinder"),
    (Tab::Disk, K::TabDiskUsage, "internaldrive"),
    (Tab::Cleanup, K::TabCleanup, "sparkles"),
    (Tab::Startup, K::TabStartup, "power.circle"),
];

fn updates(ui: &mut Ui<Action>, m: &Model, mut r: Rect) {
    let mut line = r.take_top(20.0);
    let version = format!("MinimalAD {}", env!("CARGO_PKG_VERSION"));
    ui.p.text(&version, line.take_top(20.0), theme::caption(), ui.t.text2, 0.0);
    r.take_top(4.0);
    let (text, action) = match &m.update {
        Update::Unknown => (m.t(K::UpdateCheck).into(), Action::CheckUpdate),
        Update::Checking => (m.t(K::UpdateChecking).into(), Action::CheckUpdate),
        Update::Latest => (m.t(K::UpdateLatest).into(), Action::CheckUpdate),
        Update::Failed(_) => (m.t(K::UpdateCheck).into(), Action::CheckUpdate),
        Update::Available(r) => {
            let version = r.version.to_string();
            (m.lang().tf(K::UpdateOpenRelease, &[version.into()]), Action::OpenRelease)
        }
        Update::Downloading(percent, _) => {
            (m.lang().tf(K::UpdateDownloadingFmt, &[percent.to_string().into()]), Action::CancelUpdate)
        }
        Update::Installing => (m.t(K::UpdateInstalling).into(), Action::CheckUpdate),
    };
    let tone = if action == Action::OpenRelease { Tone::Primary } else { Tone::Normal };
    let disabled = matches!(m.update, Update::Checking | Update::Installing);
    ui.button(r.take_top(26.0), Button { text: &text, tone, disabled, ..Default::default() }, action);
}

/// Draws the current page and returns its height.
pub fn page(ui: &mut Ui<Action>, m: &Model, size: (f64, f64)) -> f64 {
    ui.p.rect(Rect::new(0.0, 0.0, size.0, size.1), ui.t.window);
    match m.tab {
        Tab::Performance => performance(ui, m, size.0),
        Tab::Capture => super::capture_page::draw(ui, m, size.0),
        Tab::Disk => super::disk_page::draw(ui, m, size),
        Tab::Cleanup => super::cleanup_page::draw(ui, m, size.0),
        Tab::Startup => super::startup_page::draw(ui, m, size.0),
    }
}

/// Title and description of a page. Returns the rest.
pub fn title(ui: &mut Ui<Action>, w: f64, title: &str, text: &str) -> Rect {
    let mut r = Rect::new(24.0, 20.0, w - 48.0, 1e6);
    ui.p.text(title, r.take_top(24.0), theme::title(), ui.t.text, 0.0);
    r.take_top(2.0);
    let used = ui.paragraph(r.x, r.y, r.w, text, theme::body(), ui.t.text2);
    r.take_top(used + GAP);
    r
}

fn performance(ui: &mut Ui<Action>, m: &Model, w: f64) -> f64 {
    let mut r = title(ui, w, m.t(K::PerfSetTitle), m.t(K::PerfSetDesc));
    overview(ui, m, r.take_top(124.0));
    r.take_top(GAP);

    // Two columns, or one when labels would not fit.
    if w < 640.0 {
        for part in [general, style, alerts, metrics] {
            r = part(ui, m, r);
        }
        return r.y + 10.0;
    }
    let (left, right) = {
        let mut c = r.columns(2, GAP);
        (c.next().unwrap(), c.next().unwrap())
    };
    let left = general(ui, m, left);
    let left_end = style(ui, m, left);
    let right = alerts(ui, m, right);
    let right_end = metrics(ui, m, right);
    left_end.y.max(right_end.y) + 10.0
}

fn overview(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let t = ui.t;
    let s = m.snapshot.clone().unwrap_or_default();
    let recent: Vec<_> = m.history.recent(90).collect();
    let colors = &m.config.performance;
    let speed = |v: f64| fmt::bytes_per_sec(v);
    let io_peak = |a: &[f32]| a.iter().copied().fold(1.0, f32::max) * 1.15;
    let cards = [
        ("CPU", format!("{:.0}%", s.cpu), m.cpu_brand.clone(), t.signal(colors.color_for(s.cpu))),
        (
            m.t(K::MetricMemory),
            format!("{:.0}%", s.ram),
            m.lang().tf(K::PerfMemUsedFmt, &[s.ram_used_gb.into(), s.ram_total_gb.into()]),
            t.signal(colors.color_for(s.ram)),
        ),
        (m.t(K::MetricDisk), speed(s.disk_read_bps + s.disk_write_bps), String::new(), t.accent_text),
        (m.t(K::MetricNetwork), speed(s.net_down_bps + s.net_up_bps), String::new(), t.accent_text),
    ];
    for (i, (cell, (title, value, detail, color))) in r.columns(4, 12.0).zip(cards).enumerate() {
        let mut c = ui.card(cell);
        ui.p.text(title, c.take_top(16.0), theme::caption(), t.text2, 0.0);
        ui.p.text(&value, c.take_top(26.0), minimalad_ui::Font::new(19.0, Weight::Semibold).digits(), color, 0.0);
        let detail = match i {
            2 => format!("R {}  W {}", fmt::compact_speed(s.disk_read_bps), fmt::compact_speed(s.disk_write_bps)),
            3 => format!("↓ {}  ↑ {}", fmt::compact_speed(s.net_down_bps), fmt::compact_speed(s.net_up_bps)),
            _ => detail,
        };
        ui.p.text(&detail, c.take_top(15.0), theme::caption().digits(), t.text2, 0.0);
        c.take_top(5.0);
        let values: Vec<f32> = recent
            .iter()
            .map(|p| match i {
                0 => p.cpu,
                1 => p.ram,
                2 => p.disk_read_mbps + p.disk_write_mbps,
                _ => p.net_down_kbps + p.net_up_kbps,
            })
            .collect();
        let max = if i < 2 { 100.0 } else { io_peak(&values) };
        chart(ui.p, t, c, &[Series { values: &values, color, fill: true }], max);
    }
}

/// A card with a title and `height` of content. Returns the content area and what is left below.
pub fn section(ui: &mut Ui<Action>, mut r: Rect, title: &str, height: f64) -> (Rect, Rect) {
    let mut inner = ui.card(r.take_top(height + 50.0)).inset(4.0, 0.0);
    ui.p.text(title, inner.take_top(18.0), theme::heading(), ui.t.text, 0.0);
    inner.take_top(8.0);
    r.take_top(GAP);
    (inner, r)
}

fn labeled(ui: &mut Ui<Action>, r: &mut Rect, label: &str) -> Rect {
    ui.p.text(label, r.take_top(18.0), theme::caption(), ui.t.text2, 0.0);
    let cell = r.take_top(26.0);
    r.take_top(9.0);
    cell
}

fn general(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let c = &m.config.performance;
    let (mut r, rest) = section(ui, r, m.t(K::PerfSettingsGeneral), 34.0 + 3.0 * 26.0 + 5.0 * 53.0);
    ui.toggle(r.take_top(26.0), m.t(K::PerfSetEnable), c.enabled, Action::Enable(!c.enabled));
    ui.toggle(r.take_top(26.0), m.t(K::PerfSetAutoStart), m.login_item, Action::LoginItem(!m.login_item));
    let auto = m.config.auto_check_updates;
    ui.toggle(r.take_top(26.0), m.t(K::UpdateAutoCheck), auto, Action::AutoUpdate(!auto));
    let on = m.diagnostics.is_some();
    ui.toggle(r.take_top(26.0), m.t(K::DiagOpen), on, Action::Diagnostics);
    r.take_top(8.0);
    let cell = labeled(ui, &mut r, m.t(K::PerfSetPlacementLabel));
    let place = |p, key| (m.t(key), c.placement_mode == p, Action::Place(p));
    ui.segments(
        cell,
        [
            place(Placement::MenuBar, K::PerfPlaceMenuBar),
            place(Placement::FloatingDocked, K::PerfPlaceFloating),
            place(Placement::IconOnly, K::PerfPlaceIconOnly),
        ],
    );
    let cell = labeled(ui, &mut r, m.t(K::PerfSetDisplayModeLabel));
    let names = match m.lang() {
        Lang::En => ["Compact", "Standard", "Graph"],
        Lang::Zh => ["紧凑", "标准", "图表"],
        Lang::Fr => ["Compact", "Standard", "Graphique"],
    };
    let mode = |i: usize, d| (names[i], c.display_mode == d, Action::Mode(d));
    ui.segments(cell, [mode(0, DisplayMode::Compact), mode(1, DisplayMode::Standard), mode(2, DisplayMode::Graph)]);
    let cell = labeled(ui, &mut r, m.t(K::PerfSetIntervalLabel));
    let interval = |text, ms| (text, c.refresh_interval_ms == ms, Action::Interval(ms));
    ui.segments(cell, [interval("0.5 s", 500), interval("1 s", 1000), interval("2 s", 2000), interval("5 s", 5000)]);
    let cell = labeled(ui, &mut r, m.t(K::PerfSetRetentionLabel));
    let keep = |text, hours| (text, c.history_retention_hours == hours, Action::Retention(hours));
    ui.segments(cell, [keep("1 h", 1), keep("6 h", 6), keep("12 h", 12), keep("24 h", 24)]);
    let cell = labeled(ui, &mut r, m.t(K::PerfSetThemeLabel));
    let look = |f, key| (m.t(key), c.theme_mode == f, Action::FlyoutTheme(f));
    ui.segments(
        cell,
        [
            look(FlyoutTheme::Auto, K::PerfThemeAuto),
            look(FlyoutTheme::Light, K::ThemeLight),
            look(FlyoutTheme::Dark, K::ThemeDark),
        ],
    );
    rest
}

fn style(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let c = &m.config.performance;
    let (mut r, rest) = section(ui, r, m.t(K::PerfSetStyleTitle), 100.0 + 2.0 * 30.0);
    let (size, gap) = (c.font_size, c.item_spacing);
    let less = (size > 8.0).then_some(Action::FontSize(size - 1.0));
    let more = (size < 16.0).then_some(Action::FontSize(size + 1.0));
    ui.stepper(r.take_top(28.0), m.t(K::PerfSetFontSizeLabel), &format!("{size:.0} pt"), less, more);
    let less = (gap > 2).then(|| Action::Spacing(gap - 2));
    let more = (gap < 28).then(|| Action::Spacing(gap + 2));
    ui.stepper(r.take_top(28.0), m.t(K::PerfSetSpacingLabel), &format!("{gap} pt"), less, more);
    r.take_top(8.0);
    let colors = [
        (K::PerfSetColorLow, &c.color_low),
        (K::PerfSetColorMed, &c.color_medium),
        (K::PerfSetColorHigh, &c.color_high),
        (K::PerfSetColorCrit, &c.color_critical),
    ];
    let area = r.take_top(60.0);
    for (i, (key, hex)) in colors.into_iter().enumerate() {
        let row = Rect { y: area.y + (i / 2) as f64 * 30.0, h: 24.0, ..area };
        let mut cell = row.columns(2, 12.0).nth(i % 2).unwrap();
        let (over, _) = ui.hit(cell, Role::Button, &format!("{} {hex}", m.t(key)), None, Action::PickColor(i));
        let swatch = cell.take_right(34.0).inset(0.0, 2.0);
        ui.p.fill(swatch, 5.0, minimalad_ui::Color::parse(hex).unwrap_or(ui.t.accent));
        ui.p.border(swatch, 5.0, 1.0, if over { ui.t.text } else { ui.t.input_border });
        ui.p.text(m.t(key), cell, theme::caption(), ui.t.text, 0.0);
    }
    let mut line = r.take_top(28.0);
    let restore = Button { text: m.t(K::PerfBtnRestoreDefault), ..Default::default() };
    let w = ui.button_width(&restore);
    ui.button(line.take_left(w), restore, Action::RestoreDefaults);
    rest
}

fn metrics(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let c = &m.config.performance;
    let hint = m.t(K::PerfSetMetricsHint);
    let lines = ui.p.wrap(hint, r.w - 32.0, theme::caption()).len() as f64 * 16.0;
    let (mut r, rest) = section(ui, r, m.t(K::PerfSetMetricsTitle), lines + 6.0 + 6.0 * 28.0);
    let used = ui.paragraph(r.x, r.y, r.w, hint, theme::caption(), ui.t.text2);
    r.take_top(used + 6.0);
    let last = c.metric_order.len() - 1;
    for (i, &metric) in c.metric_order.iter().enumerate() {
        let mut row = r.take_top(28.0);
        for (symbol, key, by, possible) in
            [("chevron.down", K::PerfBtnMoveDown, 1, i < last), ("chevron.up", K::PerfBtnMoveUp, -1, i > 0)]
        {
            let hint = format!("{} {}", metric.label(), m.t(key));
            let style = Button { symbol: Some(symbol), hint: &hint, disabled: !possible, ..Default::default() };
            ui.button(row.take_right(26.0).inset(0.0, 3.0), style, Action::MoveMetric(metric, by));
            row.take_right(4.0);
        }
        row.take_right(8.0);
        let on = c.shows(metric);
        ui.toggle(row, metric.label(), on, Action::ShowMetric(metric, !on));
    }
    rest
}

fn alerts(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let t = ui.t;
    let c = &m.config.performance;
    let rows = m.spikes.len().min(5);
    let (mut r, rest) = section(ui, r, m.t(K::PerfSetAlertTitle), 26.0 + 56.0 + 44.0 + rows as f64 * 36.0 + 36.0);
    ui.toggle(r.take_top(26.0), m.t(K::PerfSetAlertEnable), c.cpu_alert_enabled, Action::Alert(!c.cpu_alert_enabled));
    let (limit, seconds) = (c.cpu_alert_threshold, c.cpu_alert_duration_seconds);
    let less = (limit > 20.0).then_some(Action::AlertThreshold(limit - 5.0));
    let more = (limit < 100.0).then_some(Action::AlertThreshold(limit + 5.0));
    ui.stepper(r.take_top(28.0), m.t(K::PerfSetThresholdLabel), &format!("{limit:.0}%"), less, more);
    let less = (seconds > 3).then(|| Action::AlertDuration((seconds - 5).max(3)));
    let more = (seconds < 120).then(|| Action::AlertDuration((seconds + 5).min(120)));
    ui.stepper(r.take_top(28.0), m.t(K::PerfSetDurationLabel), &format!("{seconds} s"), less, more);
    r.take_top(8.0);
    ui.paragraph(r.x, r.y, r.w, &spike_summary(m), theme::caption(), t.text2);
    r.take_top(36.0);
    for s in m.spikes.iter().take(5) {
        let mut row = r.take_top(36.0);
        ui.p.rect(Rect { h: 0.5, ..row }, t.border);
        let peak = format!("{:.0}%", s.peak_cpu_percent);
        let color = t.signal(c.color_for(s.peak_cpu_percent));
        ui.p.text(&peak, row.take_right(48.0), theme::number(), color, 1.0);
        let when = format!("{} • {:.0} s", time::local_date_time(s.started), s.duration_seconds);
        ui.p.text(&when, row.take_top(20.0), theme::caption().digits(), t.text, 0.0);
        ui.p.text(&s.top_processes.join(", "), row.take_top(14.0), theme::caption(), t.text2, 0.0);
    }
    r.take_top(8.0);
    let mut line = r.take_top(28.0);
    let clear = Button { text: m.t(K::PerfBtnClearSpikes), disabled: rows == 0, ..Default::default() };
    let w = ui.button_width(&clear);
    ui.button(line.take_left(w), clear, Action::ClearSpikes);
    line.take_left(8.0);
    let export = Button { text: m.t(K::PerfBtnExportCsv), ..Default::default() };
    let w = ui.button_width(&export).min(line.w);
    ui.button(line.take_left(w), export, Action::ExportHistory);
    rest
}
