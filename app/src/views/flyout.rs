//! The performance details that open from the menu bar.
use crate::model::{Action, Model, TopBy};
use minimalad_core::{fmt, time, K};
use minimalad_monitor::{HistoryPoint, ProcessEntry, TimeRange};
use minimalad_ui::{chart, theme, Button, Color, Font, Rect, Series, Ui, Weight};

pub const SIZE: (f64, f64) = (476.0, 640.0);

/// Percent with the color for its level.
fn percent(ui: &Ui<Action>, m: &Model, value: Option<f64>) -> (String, Color) {
    match value {
        Some(v) => (format!("{v:.1}%"), ui.t.signal(m.config.performance.color_for(v))),
        None => ("N/A".into(), ui.t.text2),
    }
}

pub fn draw(ui: &mut Ui<Action>, m: &Model, (w, h): (f64, f64)) {
    let t = ui.t;
    let all = Rect::new(0.0, 0.0, w, h);
    ui.p.fill(all, theme::radius::PANEL, t.window);
    ui.p.border(all, theme::radius::PANEL, 1.0, t.border);
    let mut r = all.inset(13.0, 13.0);
    header(ui, m, r.take_top(30.0));
    r.take_top(8.0);
    let mut footer = r;
    footer.take_top(r.h - 28.0);
    let points = m.points();
    cpu(ui, m, r.take_top(cpu_height(m)), &points);
    r.take_top(8.0);
    let row = r.take_top(92.0);
    let [left, right] = [0, 1].map(|i| row.columns(2, 8.0).nth(i).unwrap());
    memory_and_gpu(ui, m, left, right, &points);
    r.take_top(8.0);
    io_and_summary(ui, m, r.take_top(92.0));
    r.take_top(8.0);
    processes(ui, m, Rect { h: footer.y - r.y - 8.0, ..r });

    let monitor = m.t(K::PerfBtnActivityMonitor);
    let style = Button { text: monitor, symbol: Some("chart.xyaxis.line"), ..Default::default() };
    let w = ui.button_width(&style);
    ui.button(footer.take_left(w), style, Action::ActivityMonitor);
    let style = Button { text: m.t(K::PerfBtnOpenSettings), symbol: Some("gearshape"), ..Default::default() };
    let w = ui.button_width(&style);
    ui.button(footer.take_right(w), style, Action::OpenMain);
}

fn header(ui: &mut Ui<Action>, m: &Model, mut r: Rect) {
    let icon = |symbol, hint, on| Button { symbol: Some(symbol), hint, on, ..Default::default() };
    let pin = if m.pinned { "pin.fill" } else { "pin" };
    for (style, action) in [
        (icon("xmark", m.t(K::ShotClose), false), Action::CloseFlyout),
        (icon("gearshape", m.t(K::PerfBtnOpenSettings), false), Action::OpenMain),
        (icon(pin, m.t(K::PerfFlyoutPinTip), m.pinned), Action::Pin),
        (
            icon("record.circle", m.t(if m.recording { K::MenuRecordStop } else { K::MenuRecord }), m.recording),
            Action::Record,
        ),
        (icon("camera.viewfinder", m.t(K::MenuScreenshot), false), Action::Screenshot),
    ] {
        ui.button(r.take_right(26.0).inset(0.0, 3.0), style, action);
        r.take_right(5.0);
    }
    let ranges = TimeRange::ALL.map(|x| (x.label(), m.range == x, Action::Range(x)));
    ui.segments(r.take_right(150.0).inset(0.0, 3.0), ranges);
    r.take_right(8.0);
    let interval = m.config.performance.refresh_interval_ms;
    let clock = m.snapshot.as_ref().map_or("--".into(), |s| time::local_hms(s.timestamp));
    ui.p.text(m.t(K::TabPerfMonitor), r.take_top(16.0), theme::heading(), ui.t.text, 0.0);
    ui.p.text(&format!("{clock} • {interval} ms"), r, theme::caption().digits(), ui.t.text2, 0.0);
}

fn core_columns(m: &Model) -> usize {
    if m.cores > 12 {
        8
    } else {
        5
    }
}

fn cpu_height(m: &Model) -> f64 {
    20.0 + 18.0 + 6.0 + 50.0 + 8.0 + m.cores.div_ceil(core_columns(m)) as f64 * 20.0
}

fn cpu(ui: &mut Ui<Action>, m: &Model, r: Rect, points: &[HistoryPoint]) {
    let mut r = ui.card(r).inset(-2.0, -2.0);
    let t = ui.t;
    let mut head = r.take_top(18.0);
    let (value, color) = percent(ui, m, m.snapshot.as_ref().map(|s| s.cpu));
    head.take_left(ui.p.text("CPU", head, theme::heading(), t.text, 0.0) + 8.0);
    head.take_left(ui.p.text(&value, head, theme::heading().digits(), color, 0.0) + 8.0);
    let mut detail = m.lang().tf(K::PerfCoresFmt, &[m.cores.into()]);
    if let Some(mhz) = m.snapshot.as_ref().and_then(|s| s.cpu_mhz) {
        detail = format!("{:.2} GHz • {detail}", mhz / 1000.0);
    }
    ui.p.text(&format!("{} • {detail}", m.cpu_brand), head, theme::caption(), t.text2, 1.0);
    r.take_top(6.0);
    let values: Vec<f32> = points.iter().map(|p| p.cpu).collect();
    chart(ui.p, t, r.take_top(50.0), &[Series { values: &values, color, fill: true }], 100.0);
    r.take_top(8.0);
    let count = core_columns(m);
    let small = Font::new(10.0, Weight::Regular).digits();
    for i in 0..m.cores {
        let load = m.snapshot.as_ref().and_then(|s| s.per_core.get(i)).copied().unwrap_or(0.0);
        let mut cell =
            Rect { y: r.y + (i / count) as f64 * 20.0, h: 18.0, ..r }.columns(count, 8.0).nth(i % count).unwrap();
        let line = cell.take_top(13.0);
        ui.p.text(&format!("C{i}"), line, small, t.text2, 0.0);
        ui.p.text(&format!("{load:.0}%"), line, small, t.text, 1.0);
        let color = t.signal(m.config.performance.color_for(f64::from(load)));
        ui.bar(cell.take_top(4.0), f64::from(load) / 100.0, color);
    }
}

fn memory_and_gpu(ui: &mut Ui<Action>, m: &Model, left: Rect, right: Rect, points: &[HistoryPoint]) {
    let s = m.snapshot.as_ref();
    let lang = m.lang();
    let ram = s.map(|s| lang.tf(K::PerfMemUsedFmt, &[s.ram_used_gb.into(), s.ram_total_gb.into()]));
    let gpu = s.map(|s| s.gpu.used_mb.map_or(s.gpu.name.clone(), |u| lang.tf(K::PerfGpuMemFmt, &[u.into()])));
    let ram_line: Vec<f32> = points.iter().map(|p| p.ram).collect();
    let gpu_line: Vec<f32> = points.iter().map(|p| p.gpu).collect();
    for (r, title, value, detail, line) in
        [(left, "RAM", s.map(|s| s.ram), ram, ram_line), (right, "GPU", s.and_then(|s| s.gpu.percent), gpu, gpu_line)]
    {
        let mut r = ui.card(r).inset(-2.0, -3.0);
        let mut head = r.take_top(16.0);
        let (value, color) = percent(ui, m, value);
        head.take_left(ui.p.text(title, head, theme::heading(), ui.t.text, 0.0) + 8.0);
        head.take_left(ui.p.text(&value, head, theme::heading().digits(), color, 0.0) + 8.0);
        ui.p.text(detail.as_deref().unwrap_or("--"), head, theme::caption().digits(), ui.t.text2, 1.0);
        r.take_top(5.0);
        chart(ui.p, ui.t, r, &[Series { values: &line, color, fill: true }], 100.0);
    }
}

fn io_and_summary(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let mut r = ui.card(r).inset(-2.0, -3.0);
    let t = ui.t;
    let s = m.snapshot.clone().unwrap_or_default();
    let row = r.take_top(34.0);
    let rate = fmt::bytes_per_sec;
    for (mut cell, (title, a, b)) in row.columns(2, 12.0).zip([
        (m.t(K::MetricDisk), format!("R {}", rate(s.disk_read_bps)), format!("W {}", rate(s.disk_write_bps))),
        (m.t(K::MetricNetwork), format!("↓ {}", rate(s.net_down_bps)), format!("↑ {}", rate(s.net_up_bps))),
    ]) {
        ui.p.text(title, cell.take_top(16.0), theme::strong(), t.text, 0.0);
        ui.p.text(&format!("{a}   {b}"), cell.take_top(16.0), theme::caption().digits(), t.text2, 0.0);
    }
    ui.p.rect(Rect { h: 0.5, ..r }, t.border);
    r.take_top(4.0);
    let line = r.take_top(16.0);
    let (average, peak) = m.history.cpu_summary();
    let own = format!("CPU {:.2}% • RAM {:.1} MB", s.app_cpu, s.app_memory_mb);
    ui.p.text(&format!("MinimalAD  {own}"), line, theme::caption().digits(), t.text2, 0.0);
    let day = m.lang().tf(K::PerfCpu24hFmt, &[average.into(), peak.into()]);
    let half = Rect { x: line.x + line.w * 0.5, w: line.w * 0.5, ..line };
    ui.p.text(&day, half, theme::caption().digits(), t.text2, 1.0);
    ui.p.text(&spike_summary(m), r.take_top(16.0), theme::caption(), t.text2, 0.0);
}

pub fn spike_summary(m: &Model) -> String {
    let c = &m.config.performance;
    let Some(s) = m.spikes.first() else {
        let args = [c.cpu_alert_threshold.into(), c.cpu_alert_duration_seconds.into()];
        return m.lang().tf(K::PerfNoSpikesFmt, &args);
    };
    let dev = s.correlated_dev_processes.iter().take(3).cloned().collect::<Vec<_>>().join(", ");
    let dev = if dev.is_empty() { m.t(K::PerfNoDevCorr).to_string() } else { dev };
    let at = time::local_hms(s.started);
    m.lang().tf(K::PerfLastSpikeFmt, &[at.into(), s.duration_seconds.into(), s.peak_cpu_percent.into(), dev.into()])
}

fn processes(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let mut r = ui.card(r).inset(-2.0, -3.0);
    let t = ui.t;
    let mut head = r.take_top(22.0);
    let tabs = [("CPU", TopBy::Cpu), ("RAM", TopBy::Memory), ("Disk I/O", TopBy::Disk)];
    ui.segments(head.take_right(170.0), tabs.map(|(n, by)| (n, m.top == by, Action::Top(by))));
    ui.p.text(m.t(K::PerfTopProcsTitle), head, theme::heading(), t.text, 0.0);
    r.take_top(4.0);
    let empty = Vec::new();
    let list: &Vec<ProcessEntry> = m.snapshot.as_ref().map_or(&empty, |s| match m.top {
        TopBy::Cpu => &s.top_cpu,
        TopBy::Memory => &s.top_memory,
        TopBy::Disk => &s.top_disk,
    });
    let numbers = theme::caption().digits();
    let height = (r.h / 10.0).min(18.0);
    for p in list {
        let mut row = r.take_top(height);
        let disk = if p.disk_bps > 0.0 { format!("{}/s", fmt::compact_speed(p.disk_bps)) } else { "0".into() };
        ui.p.text(&disk, row.take_right(60.0), numbers, t.text2, 1.0);
        ui.p.text(&format!("{:.0} MB", p.memory_mb), row.take_right(66.0), numbers, t.text2, 1.0);
        let color = t.signal(m.config.performance.color_for(p.cpu));
        ui.p.text(&format!("{:.1}%", p.cpu), row.take_right(50.0), numbers, color, 1.0);
        row.take_right(6.0);
        let badge = if p.dev_tool { 32.0 } else { 0.0 };
        let name = Rect { w: row.w - badge, ..row };
        let used = ui.p.text(&p.name, name, Font::new(11.5, Weight::Regular), t.text, 0.0);
        if p.dev_tool {
            ui.badge(row.x + used + 5.0, row.y + (height - 15.0) / 2.0 - 1.0, "DEV", t.info);
        }
    }
}
