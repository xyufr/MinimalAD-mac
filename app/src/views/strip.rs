//! The readings in the menu bar and in the floating panel.
use crate::model::Model;
use minimalad_config::{DisplayMode, Metric, PerformanceConfig};
use minimalad_core::fmt::compact_speed;
use minimalad_monitor::HistoryPoint;
use minimalad_ui::{theme, Color, Font, Painter, Rect, Tokens, Weight};

/// Samples in a sparkline.
pub const SPARK_POINTS: usize = 40;
pub const FLOATING_HEIGHT: f64 = 30.0;
const MB: f64 = 1_048_576.0;

pub struct Reading {
    pub label: &'static str,
    pub value: String,
    pub percent: f64,
    pub color: Color,
}

pub fn reading(m: &Model, metric: Metric, t: &Tokens) -> Reading {
    let config = &m.config.performance;
    let (value, percent, level) = match &m.snapshot {
        None => ("--".into(), 0.0, 0.0),
        Some(s) => {
            let whole = |v: f64| (format!("{v:.0}%"), v, v);
            match metric {
                Metric::Cpu => whole(s.cpu),
                Metric::Ram => whole(s.ram),
                Metric::Gpu => s.gpu.percent.map_or(("N/A".into(), 0.0, 0.0), whole),
                Metric::Ssd => {
                    let total = s.disk_read_bps + s.disk_write_bps;
                    let percent = (total / (250.0 * MB) * 100.0).min(100.0);
                    (compact_speed(total), percent, percent)
                }
                Metric::Net => {
                    let percent = ((s.net_down_bps + s.net_up_bps) / (25.0 * MB) * 100.0).min(100.0);
                    (format!("↓{}", compact_speed(s.net_down_bps)), percent, percent)
                }
                Metric::App => (format!("{:.1}%", s.app_cpu), (s.app_cpu * 10.0).min(100.0), s.app_cpu),
            }
        }
    };
    Reading { label: metric.label(), value, percent, color: t.signal(config.color_for(level)) }
}

fn item_width(config: &PerformanceConfig, metric: Metric) -> f64 {
    let wide = matches!(metric, Metric::Net | Metric::Ssd);
    let base = match config.display_mode {
        DisplayMode::Graph => 78.0,
        _ if wide => 68.0,
        DisplayMode::Compact => 52.0,
        DisplayMode::Standard => 56.0,
    };
    base * config.font_size / 11.0
}

fn padding(floating: bool) -> f64 {
    if floating {
        10.0
    } else {
        6.0
    }
}

pub fn width(config: &PerformanceConfig, floating: bool) -> f64 {
    let items: Vec<f64> = config.visible_metrics().map(|m| item_width(config, m)).collect();
    if items.is_empty() {
        return 28.0;
    }
    let gaps = config.item_spacing as f64 * (items.len() - 1) as f64;
    (items.iter().sum::<f64>() + gaps + 2.0 * padding(floating)).clamp(40.0, 720.0).ceil()
}

/// Everything that decides how the strip looks. Equal keys mean that it need not be drawn again.
pub fn key(m: &Model) -> String {
    use std::fmt::Write;
    let c = &m.config.performance;
    let mut key = String::with_capacity(64);
    for metric in c.visible_metrics() {
        let r = reading(m, metric, &theme::DARK);
        // Bars move in steps of about half a point.
        let _ = write!(key, "{}{}:{:x}|", r.value, (r.percent / 1.5) as i32, r.color.0);
    }
    if c.display_mode == DisplayMode::Graph {
        let _ = write!(key, "{:?}", m.snapshot.as_ref().map(|s| s.timestamp));
    }
    key
}

pub fn draw(p: &Painter, m: &Model, (w, h): (f64, f64), dark: bool, hover: bool, floating: bool) {
    let config = &m.config.performance;
    let t = if dark { &theme::DARK } else { &theme::LIGHT };
    let all = Rect::new(0.0, 0.0, w, h);
    let ink = if dark { Color::rgb(0xFFFFFF) } else { Color::rgb(0x0F172A) };
    if floating {
        p.fill(all, 9.0, t.window.alpha(if hover { 0.96 } else { 0.88 }));
        p.border(all, 9.0, 1.0, ink.alpha(0.2));
    } else if hover {
        p.fill(all.inset(1.0, 1.0), 5.0, ink.alpha(0.1));
    }
    let metrics: Vec<Metric> = config.visible_metrics().collect();
    if metrics.is_empty() {
        p.symbol("waveform.path.ecg", all, 13.0, Weight::Semibold, ink);
        return;
    }
    let size = config.font_size;
    let label_font = Font::new((size * 0.78).max(8.0), Weight::Medium);
    let value_font = Font::new((size * 0.9).max(9.0), Weight::Semibold).digits();
    let label_color = ink.alpha(0.8);
    let inner = all.inset(padding(floating), 0.0);
    let spark: Vec<HistoryPoint> = match config.display_mode {
        DisplayMode::Graph => m.history.recent(SPARK_POINTS).collect(),
        _ => Vec::new(),
    };
    for (slot, metric) in inner.columns(metrics.len(), config.item_spacing as f64).zip(metrics) {
        let r = reading(m, metric, t);
        match config.display_mode {
            DisplayMode::Compact => {
                let label = p.text_width(r.label, label_font);
                let total = label + 3.0 + p.text_width(&r.value, value_font);
                let x = slot.x + ((slot.w - total) / 2.0).max(0.0);
                p.text(r.label, Rect { x, w: label + 1.0, ..slot }, label_font, label_color, 0.0);
                p.text(&r.value, Rect { x: x + label + 3.0, w: total, ..slot }, value_font, r.color, 0.0);
            }
            DisplayMode::Standard => {
                let line = Rect { y: slot.y - 2.0, ..slot };
                p.text(r.label, line, label_font, label_color, 0.0);
                p.text(&r.value, line, value_font, r.color, 1.0);
                let bar = Rect::new(slot.x, (h / 2.0 + size * 0.5).min(h - 5.0).round(), slot.w, 3.0);
                p.fill(bar, 1.5, ink.alpha(0.18));
                if r.percent > 1.0 {
                    let w = (bar.w * r.percent.min(100.0) / 100.0).max(3.0);
                    p.fill(Rect { w, ..bar }, 1.5, r.color);
                }
            }
            DisplayMode::Graph => {
                let mut graph = slot;
                let text = graph.take_left(slot.w * 0.48);
                let half = size * 0.55;
                let shifted = |dy: f64| Rect { y: text.y + dy, ..text };
                p.text(r.label, shifted(-half), Font::new(size * 0.7, Weight::Medium), label_color, 0.0);
                let small = Font::new(size * 0.8, Weight::Semibold).digits();
                p.text(&r.value, shifted(half), small, r.color, 0.0);
                sparkline(p, graph.inset(1.0, 3.0), &spark, metric, r.color);
            }
        }
    }
}

fn sparkline(p: &Painter, r: Rect, points: &[HistoryPoint], metric: Metric, color: Color) {
    p.fill(r, 3.0, color.alpha(0.12));
    let value = |h: &HistoryPoint| match metric {
        Metric::Cpu => h.cpu / 100.0,
        Metric::Ram => h.ram / 100.0,
        Metric::Gpu => h.gpu.max(0.0) / 100.0,
        Metric::App => h.app_cpu / 100.0,
        Metric::Ssd => (h.disk_read_mbps + h.disk_write_mbps) / 200.0,
        Metric::Net => (h.net_down_kbps + h.net_up_kbps) / 2048.0,
    };
    if points.len() < 2 {
        return;
    }
    let inner = r.inset(1.5, 1.5);
    let step = inner.w / (points.len() - 1) as f64;
    let at = |(i, h): (usize, &HistoryPoint)| {
        (inner.x + i as f64 * step, inner.bottom() - inner.h * f64::from(value(h).clamp(0.0, 1.0)))
    };
    let line = || points.iter().enumerate().map(at);
    p.clipped(r, 3.0, || {
        p.polygon(line().chain([(inner.right(), r.bottom()), (inner.x, r.bottom())]), color.alpha(0.25));
        p.polyline(line(), 1.25, color);
    });
}
