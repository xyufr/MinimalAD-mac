//! LaunchAgents and LaunchDaemons: a list, and details of the chosen one below its row.
use super::main_window::title;
use crate::{
    model::{Action, Model},
    startup_items::{access, is_orphan, notes, publisher, visible, Act},
};
use minimalad_core::K;
use minimalad_startup::{Access, Item, Source};
use minimalad_ui::{theme, Button, Font, Rect, Role, Tone, Ui, Weight};

const ROW: f64 = 32.0;

pub fn draw(ui: &mut Ui<Action>, m: &Model, w: f64) -> f64 {
    let s = &m.startup;
    let mut r = title(ui, w, m.t(K::StartupTitle), m.t(K::StartupDesc));
    let mut line = r.take_top(28.0);
    let (btn_key, btn_symbol, btn_tone) = if s.report.is_none() {
        (K::DiskScan, "play.fill", Tone::Primary)
    } else {
        (K::StartupRefresh, "arrow.clockwise", Tone::Normal)
    };
    let style =
        Button { text: m.t(btn_key), symbol: Some(btn_symbol), tone: btn_tone, disabled: s.busy, ..Default::default() };
    let width = ui.button_width(&style);
    ui.button(line.take_right(width), style, Action::Startup(Act::Refresh));
    line.take_right(16.0);
    for (key, on, act) in
        [(K::StartupHideApple, s.hide_apple, Act::HideApple), (K::StartupEnabledOnly, s.enabled_only, Act::EnabledOnly)]
    {
        let width = (ui.p.text_width(m.t(key), theme::body()) + 52.0).min(line.w);
        ui.toggle(line.take_left(width), m.t(key), on, Action::Startup(act));
        line.take_left(20.0);
    }
    r.take_top(8.0);
    let Some(report) = &s.report else {
        if s.busy {
            let mut c = ui.card(r.take_top(140.0));
            c.take_top(40.0);
            ui.p.text(m.t(K::StartupLoading), c.take_top(20.0), theme::body(), ui.t.text2, 0.5);
            return r.y + 20.0;
        }
        let mut c = ui.card(r.take_top(180.0));
        c.take_top(20.0);
        ui.p.symbol("power.circle", c.take_top(48.0), 36.0, Weight::Regular, ui.t.text3);
        c.take_top(8.0);
        ui.p.text(m.t(K::StartupEmptyHint), c.take_top(20.0), theme::body(), ui.t.text2, 0.5);
        c.take_top(12.0);
        let style =
            Button { text: m.t(K::DiskScan), symbol: Some("play.fill"), tone: Tone::Primary, ..Default::default() };
        let bw = ui.button_width(&style) + 20.0;
        let row = c.take_top(28.0);
        ui.button(Rect::new(row.x + (row.w - bw) / 2.0, row.y, bw, 28.0), style, Action::Startup(Act::Refresh));
        return r.y + 20.0;
    };
    let (rows, disabled, apple) = visible(s);
    let enabled = rows.iter().filter(|i| i.enabled).count();
    let noted = rows.iter().filter(|i| !i.notes.is_empty()).count();
    let args = [rows.len(), enabled, noted, disabled, apple].map(Into::into);
    let summary = if s.busy { m.t(K::StartupLoading).into() } else { m.lang().tf(K::StartupSummaryFmt, &args) };
    ui.p.text(&summary, r.take_top(20.0), theme::caption(), ui.t.text2, 0.0);
    for e in &report.errors {
        let place = e.location.to_string_lossy().into_owned();
        let text = if e.denied {
            m.lang().tf(K::StartupDeniedFmt, &[place.into()])
        } else {
            m.lang().tf(K::StartupErrorFmt, &[place.into(), (&e.message).into()])
        };
        ui.p.text(&text, r.take_top(18.0), theme::caption(), ui.t.warn.1, 0.0);
    }
    r.take_top(8.0);

    let heights: Vec<f64> = rows
        .iter()
        .map(|i| if s.selected.as_ref() == Some(&i.plist) { ROW + details_height(ui, m, i, r.w) } else { ROW })
        .collect();
    let height = 30.0 + heights.iter().sum::<f64>().max(80.0) + 8.0;
    let card = r.take_top(height);
    ui.card(card);
    let mut c = card.inset(6.0, 4.0);
    let columns = Columns::new(w);
    let head = c.take_top(26.0);
    columns.draw(head.inset(8.0, 0.0), |i, cell| {
        let key =
            [K::StartupColName, K::StartupColState, K::StartupColPublisher, K::StartupColSource, K::StartupColNotes];
        ui.p.text(m.t(key[i]), cell, Font::new(10.5, Weight::Semibold), ui.t.text3, 0.0);
    });
    ui.p.rect(c.take_top(1.0), ui.t.border);
    if rows.is_empty() {
        ui.p.text(m.t(K::StartupEmpty), c.take_top(80.0), theme::body(), ui.t.text2, 0.5);
    }
    for (item, height) in rows.into_iter().zip(heights) {
        let cell = c.take_top(height);
        row(ui, m, item, cell, &columns);
    }
    r.y + 20.0
}

/// Widths of the columns after the name; narrow windows show fewer.
struct Columns([f64; 4]);

impl Columns {
    fn new(w: f64) -> Self {
        Self(if w > 700.0 { [70.0, 132.0, 122.0, 130.0] } else { [82.0, 0.0, 0.0, 160.0] })
    }

    fn draw(&self, mut r: Rect, mut cell: impl FnMut(usize, Rect)) {
        for (i, &w) in self.0.iter().enumerate().rev() {
            if w > 0.0 {
                cell(i + 1, r.take_right(w));
                r.take_right(8.0);
            }
        }
        cell(0, r);
    }
}

fn source(m: &Model, i: &Item) -> &'static str {
    m.t(match i.source {
        Source::UserAgent => K::StartupSource_userLaunchAgent,
        Source::GlobalAgent => K::StartupSource_globalLaunchAgent,
        Source::SystemDaemon => K::StartupSource_systemLaunchDaemon,
    })
}

fn row(ui: &mut Ui<Action>, m: &Model, item: &Item, mut r: Rect, columns: &Columns) {
    let on = m.startup.selected.as_ref() == Some(&item.plist);
    let line = r.take_top(ROW);
    let (over, _) = ui.hit(line, Role::Row, &item.name, Some(on), Action::Startup(Act::Select(item.plist.clone())));
    let t = ui.t;
    if on || over {
        let color = if on { t.selected } else { t.control.alpha(0.5) };
        ui.p.fill(line.inset(0.0, 1.0), theme::radius::CONTROL, color);
    }
    let lang = m.lang();
    columns.draw(line.inset(8.0, 0.0), |i, cell| match i {
        0 => {
            ui.p.text(&item.name, cell, theme::strong(), if on { t.selected_text } else { t.text }, 0.0);
        }
        1 => {
            let (key, colors) =
                if item.enabled { (K::StartupState_enabled, t.ok) } else { (K::StartupState_disabled, t.neutral) };
            ui.badge(cell.x, cell.y + (ROW - 17.0) / 2.0, m.t(key), colors);
        }
        2 => {
            ui.p.text(&publisher(item, lang), cell, theme::caption(), t.text2, 0.0);
        }
        3 => {
            ui.p.text(source(m, item), cell, theme::caption(), t.text2, 0.0);
        }
        _ => {
            let text = notes(item, lang);
            let (text, color) = if text.is_empty() { ("—", t.text3) } else { (text.as_str(), t.warn.1) };
            ui.p.text(text, cell, theme::caption(), color, 0.0);
        }
    });
    if on {
        details(ui, m, item, r.inset(8.0, 0.0));
    }
}

fn facts(m: &Model, i: &Item) -> Vec<(K, String)> {
    let mut out = vec![(K::StartupDetailCommand, i.command.clone())];
    if let Some(file) = i.file.as_ref().map(|f| f.to_string_lossy()).filter(|f| !i.command.contains(&**f)) {
        out.push((K::StartupDetailFile, file.into_owned()));
    }
    out.push((K::StartupDetailLocation, i.plist.to_string_lossy().into_owned()));
    out.push((K::StartupColPublisher, publisher(i, m.lang())));
    out.push((K::StartupColSource, source(m, i).into()));
    let notes = notes(i, m.lang());
    if !notes.is_empty() {
        out.push((K::StartupDetailNotes, notes));
    }
    out
}

const LABEL: f64 = 92.0;

/// Why a password is needed, or why there is no switch.
fn hint(ui: &Ui<Action>, m: &Model, i: &Item, w: f64) -> Vec<&'static str> {
    let key = match (access(i), i.source) {
        (Access::User, _) => return Vec::new(),
        (Access::ReadOnly, _) => K::StartupNoSwitchHint,
        (Access::Admin, Source::SystemDaemon) => K::StartupAdminDaemonHint,
        (Access::Admin, _) => K::StartupAdminAgentHint,
    };
    ui.p.wrap(m.t(key), w, theme::caption())
}

fn details_height(ui: &Ui<Action>, m: &Model, i: &Item, w: f64) -> f64 {
    let lines = |(_, text): &(K, String)| ui.p.wrap(text, w - 28.0 - LABEL, theme::caption()).len().max(1);
    let hint = 18.0 * hint(ui, m, i, w - 16.0).len() as f64;
    46.0 + hint + 17.0 * facts(m, i).iter().map(lines).sum::<usize>() as f64
}

fn details(ui: &mut Ui<Action>, m: &Model, item: &Item, mut r: Rect) {
    let t = ui.t;
    r.take_top(6.0);
    for (key, text) in facts(m, item) {
        let label = m.t(key).trim_end_matches([':', '：', ' ', '\u{a0}']);
        ui.p.text(label, Rect::new(r.x, r.y, LABEL - 8.0, 16.0), theme::caption(), t.text3, 0.0);
        let lines = ui.p.wrap(&text, r.w - LABEL, theme::caption());
        for line in &lines {
            let cell = r.take_top(17.0);
            ui.p.text(line, Rect::new(r.x + LABEL, cell.y, r.w - LABEL, 16.0), theme::caption(), t.text, 0.0);
        }
        if lines.is_empty() {
            r.take_top(17.0);
        }
    }
    r.take_top(4.0);
    let mut line = r.take_top(26.0);
    let access = access(item);
    let switch = match (item.enabled, access) {
        (true, Access::Admin) => K::StartupDisableAdmin,
        (false, Access::Admin) => K::StartupEnableAdmin,
        (true, _) => K::StartupDisable,
        (false, _) => K::StartupEnable,
    };
    let symbol = if access == Access::Admin { "lock" } else { "power" };
    let mut buttons = vec![
        (switch, symbol, Act::Switch(item.plist.clone()), Tone::Primary, access == Access::ReadOnly || m.startup.busy),
        (K::StartupOpenLocation, "folder", Act::Reveal(item.plist.clone()), Tone::Normal, false),
    ];
    if is_orphan(item) {
        buttons.push((K::StartupDelete, "trash", Act::Remove(item.plist.clone()), Tone::Danger, m.startup.busy));
    }
    for (key, symbol, act, tone, disabled) in buttons {
        let style = Button { text: m.t(key), symbol: Some(symbol), tone, disabled, ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(line.take_left(width), style, Action::Startup(act));
        line.take_left(8.0);
    }
    for text in hint(ui, m, item, r.w) {
        ui.p.text(text, r.take_top(18.0), theme::caption(), t.text3, 0.0);
    }
}
