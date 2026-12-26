//! The developer performance panel: what MinimalAD itself uses.
use crate::model::{Action, Model};
use minimalad_core::K;
use minimalad_monitor::diagnostics::METRICS;
use minimalad_ui::{chart, theme, Button, Font, Rect, Series, Ui, Weight};

pub const SIZE: (f64, f64) = (560.0, 640.0);

/// In the order of `METRICS`.
const NAMES: [K; METRICS.len()] = [
    K::Diag_Cpu,
    K::Diag_Resident,
    K::Diag_Footprint,
    K::Diag_PeakMemory,
    K::Diag_Gpu,
    K::Diag_Fps,
    K::Diag_Frame,
    K::Diag_P95,
    K::Diag_P99,
    K::Diag_Latency,
    K::Diag_Threads,
    K::Diag_Allocs,
    K::Diag_AllocRate,
    K::Diag_Render,
    K::Diag_Disk,
    K::Diag_Net,
    K::Diag_Shot,
    K::Diag_Ocr,
    K::Diag_Scan,
    K::Diag_Encode,
    K::Diag_Dropped,
];

pub fn draw(ui: &mut Ui<Action>, m: &Model, (w, h): (f64, f64)) {
    let t = ui.t;
    let all = Rect::new(0.0, 0.0, w, h);
    ui.p.fill(all, theme::radius::PANEL, t.window);
    ui.p.border(all, theme::radius::PANEL, 1.0, t.border);
    let mut r = all.inset(14.0, 12.0);
    let mut head = r.take_top(36.0);
    let close = Button { symbol: Some("xmark"), hint: m.t(K::ShotClose), ..Default::default() };
    ui.button(head.take_right(26.0).inset(0.0, 6.0), close, Action::Diagnostics);
    for (key, json) in [(K::DiagExportJson, true), (K::DiagExportCsv, false)] {
        head.take_right(6.0);
        let style = Button { text: m.t(key), ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(head.take_right(width).inset(0.0, 6.0), style, Action::ExportDiagnostics { json });
    }
    ui.p.text(m.t(K::DiagTitle), head.take_top(19.0), theme::heading(), t.text, 0.0);
    ui.p.text(m.t(K::DiagHint), head, theme::caption(), t.text2, 0.0);
    r.take_top(6.0);
    let Some(d) = &m.diagnostics else { return };

    let small = Font::new(10.5, Weight::Medium);
    let split = |mut row: Rect| {
        let cells = [70.0, 70.0, 78.0].map(|w| row.take_right(w));
        row.take_right(8.0);
        let line = row.take_right(150.0);
        row.take_right(8.0);
        (row, line, cells)
    };
    let (_, _, cells) = split(r.take_top(18.0));
    for (cell, key) in cells.into_iter().zip([K::DiagPeak, K::DiagAverage, K::DiagNow]) {
        ui.p.text(m.t(key), cell, small, t.text2, 1.0);
    }
    let height = (r.h / METRICS.len() as f64).floor();
    let last = d.samples.iter().last();
    for (i, ((_, unit, value), name)) in METRICS.iter().zip(NAMES).enumerate() {
        let row = r.take_top(height);
        if i > 0 {
            ui.p.rect(Rect { h: 0.5, ..row }, t.border);
        }
        let (label, line, [peak, average, now]) = split(row);
        ui.p.text(m.t(name), label, theme::caption(), t.text, 0.0);
        let values: Vec<f32> = d.samples.iter().map(|s| value(&s)).collect();
        let (mean, top) = d.summary(*value);
        chart(
            ui.p,
            t,
            line.inset(0.0, 3.0),
            &[Series { values: &values, color: t.accent, fill: true }],
            top.max(0.001) * 1.1,
        );
        let show = |v: f32| match v {
            v if v < 0.0 => "N/A".into(),
            v if v >= 100.0 => format!("{v:.0}"),
            v => format!("{v:.2}"),
        };
        let number = theme::caption().digits();
        ui.p.text(&show(top), peak, number, t.text2, 1.0);
        ui.p.text(&show(mean), average, number, t.text2, 1.0);
        let now_text = last.map_or("--".into(), |s| format!("{} {unit}", show(value(&s))));
        ui.p.text(now_text.trim_end(), now, theme::number(), t.text, 1.0);
    }
}
