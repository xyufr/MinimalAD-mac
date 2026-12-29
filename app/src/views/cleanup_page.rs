//! Finds junk and shows what would be moved to the Trash.
use super::main_window::{title, GAP};
use crate::{
    cleaning::{texts, total_text, Act},
    model::{Action, Model},
};
use minimalad_cleaner::{Category, Findings};
use minimalad_core::{fmt, K};
use minimalad_platform_macos::permission::Permission;
use minimalad_ui::{theme, Button, Rect, Role, Tone, Ui, Weight};

const FILES_SHOWN: usize = 12;

fn size(bytes: u64) -> String {
    fmt::file_size(bytes as i64)
}

fn count(n: u64) -> String {
    fmt::grouped(n as i64)
}

pub fn draw(ui: &mut Ui<Action>, m: &Model, w: f64) -> f64 {
    let s = &m.clean;
    let mut r = title(ui, w, m.t(K::CleanupTitle), m.t(K::CleanupDesc));
    let busy = s.cancel.is_some();
    let scanned = !s.found.is_empty();
    let chosen = s.chosen();

    let mut line = r.take_top(30.0);
    let clean_tone = if scanned { Tone::Primary } else { Tone::Normal };
    let mut buttons = vec![(K::CleanupClean, "trash", Act::Clean, clean_tone, busy || chosen.is_empty())];
    if busy {
        buttons.push((K::CleanupCancel, "stop.fill", Act::Stop, Tone::Danger, false));
    } else if !scanned {
        buttons.push((K::DiskScan, "play.fill", Act::Scan, Tone::Primary, false));
    } else {
        buttons.push((K::CleanupScan, "magnifyingglass", Act::Scan, Tone::Normal, false));
    }
    for (key, symbol, action, tone, disabled) in buttons {
        let style = Button { text: m.t(key), symbol: Some(symbol), tone, disabled, ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(line.take_right(width).inset(0.0, 1.0), style, Action::Clean(action));
        line.take_right(8.0);
    }
    let all = size(s.bytes(&Category::ALL));
    let summary = if busy {
        s.progress.clone()
    } else if !scanned {
        m.t(K::CleanupEmptyHint).into()
    } else if s.found.values().all(|f| f.bytes == 0) {
        m.t(K::CleanupNothing).into()
    } else if chosen.is_empty() {
        m.lang().tf(K::CleanupFoundFmt, &[all.into()])
    } else {
        m.lang().tf(K::CleanupSummaryFmt, &[chosen.len().into(), size(s.bytes(&chosen)).into(), all.into()])
    };
    if ui.p.text_width(&summary, theme::strong()) > line.w {
        line = r.take_top(26.0);
    }
    ui.p.text(&summary, line, theme::strong(), ui.t.text, 0.0);
    r.take_top(GAP);

    if !s.done.is_empty() {
        let mut c = ui.card(r.take_top(64.0 + 18.0 * s.done.len() as f64));
        ui.p.text(m.t(K::CleanupResults), c.take_top(20.0), theme::heading(), ui.t.text, 0.0);
        ui.p.text(&total_text(s, m.lang()), c.take_top(20.0), theme::strong(), ui.t.ok.1, 0.0);
        for (category, moved) in &s.done {
            let args = [m.t(texts(*category).0).into(), size(moved.bytes).into(), count(moved.files).into()];
            let text = m.lang().tf(K::CleanupDoneLineFmt, &args);
            ui.p.text(&text, c.take_top(18.0), theme::caption(), ui.t.text2, 0.0);
        }
        r.take_top(GAP);
    }
    for category in Category::ALL.into_iter().filter(|&c| s.is_shown(c)) {
        r = row(ui, m, category, r);
    }
    r.y + 20.0 - GAP
}

fn kept(m: &Model, f: &Findings) -> String {
    let mut parts = Vec::new();
    if f.cancelled {
        parts.push(m.t(K::CleanupStatus_cancelled).to_string());
    }
    for (n, key) in [
        (f.recent, K::CleanupKeptRecentFmt),
        (f.in_use, K::CleanupKeptInUseFmt),
        (f.denied, K::CleanupKeptDeniedFmt),
        (f.links, K::CleanupKeptLinksFmt),
    ] {
        if n > 0 {
            parts.push(m.lang().tf(key, &[count(n).into()]));
        }
    }
    parts.join("; ")
}

fn row(ui: &mut Ui<Action>, m: &Model, category: Category, mut r: Rect) -> Rect {
    let s = &m.clean;
    let found = s.found.get(&category);
    let (name, description, warning) = texts(category);
    let cleanable = s.is_cleanable(category);
    let open = s.open == Some(category) && found.is_some_and(|f| !f.candidates.is_empty());
    let locked = found.is_some_and(|f| !f.cancelled && f.is_unreadable());
    let notes = found.filter(|_| !locked).map(|f| kept(m, f)).unwrap_or_default();
    let warning = if locked { Some(K::CleanupUnreadableHint) } else { warning };

    let side = 128.0;
    let width = r.w - 24.0 - 30.0 - side;
    let lines = ui.p.wrap(m.t(description), width, theme::caption()).len() as f64;
    let warned = warning.map(|k| ui.p.wrap(m.t(k), width, theme::caption()).len() as f64).unwrap_or_default();
    let listed = found.map_or(0, |f| f.candidates.len().min(FILES_SHOWN));
    let extra = if open { 12.0 + 20.0 * (listed + 1) as f64 } else { 0.0 };
    let height = 24.0 + 20.0 + (lines + warned) * 16.0 + if notes.is_empty() { 0.0 } else { 18.0 };
    let card = r.take_top(height.max(if locked { 100.0 } else { 70.0 }) + extra);
    r.take_top(GAP - 4.0);
    let mut c = ui.card(card);
    let t = ui.t;

    let check = c.take_left(30.0);
    let on = cleanable && s.selected.contains(&category);
    if cleanable && s.cancel.is_none() {
        let hit = Rect::new(check.x - 4.0, check.y - 3.0, 26.0, 26.0);
        ui.hit(hit, Role::Toggle, m.t(name), Some(on), Action::Clean(Act::Select(category)));
    }
    let place = Rect::new(check.x, check.y, 18.0, 20.0);
    if category == Category::Trash {
        ui.p.symbol("trash", place, 14.0, Weight::Medium, t.text2);
    } else {
        ui.check_box(place, on, if cleanable { t.text2 } else { t.text3.alpha(0.4) });
    }

    let full = c;
    let mut numbers = c.take_right(side);
    let known = found.filter(|f| !f.cancelled);
    let text = match known {
        _ if locked => m.t(K::CleanupUnreadable).into(),
        Some(f) => size(f.bytes),
        None => "—".into(),
    };
    ui.p.text(&text, numbers.take_top(20.0), theme::heading().digits(), t.text, 1.0);
    if locked {
        numbers.take_top(4.0);
        let style = Button { text: m.t(K::CleanupOpenPermission), tone: Tone::Primary, ..Default::default() };
        let mut line = numbers.take_top(26.0);
        let w = ui.button_width(&style).min(line.w);
        let settings = Action::PermissionSettings(Permission::FullDiskAccess);
        ui.button(line.take_right(w).inset(0.0, 1.0), style, settings);
    } else if let Some(f) = known {
        let text = m.lang().tf(K::CleanupFilesFmt, &[count(f.files).into()]);
        ui.p.text(&text, numbers.take_top(16.0), theme::caption(), t.text2, 1.0);
    }
    let button = numbers.take_top(24.0);
    if category == Category::Trash {
        let style = Button { text: m.t(K::CleanupOpenTrash), ..Default::default() };
        let mut button = button;
        let w = ui.button_width(&style).min(button.w);
        ui.button(button.take_right(w).inset(0.0, 1.0), style, Action::Clean(Act::OpenTrash));
    } else if listed > 0 {
        let style = Button { text: m.t(K::CleanupShowFiles), tone: Tone::Quiet, on: open, ..Default::default() };
        let mut button = button;
        let w = ui.button_width(&style).min(button.w);
        ui.button(button.take_right(w).inset(0.0, 1.0), style, Action::Clean(Act::Files(category)));
    }

    ui.p.text(m.t(name), c.take_top(20.0), theme::heading(), t.text, 0.0);
    let used = ui.paragraph(c.x, c.y, width, m.t(description), theme::caption(), t.text2);
    c.take_top(used);
    if let Some(warning) = warning {
        let used = ui.paragraph(c.x, c.y, width, m.t(warning), theme::caption(), t.warn.1);
        c.take_top(used);
    }
    if !notes.is_empty() {
        c.take_top(2.0);
        ui.p.text(&notes, c.take_top(16.0), theme::caption(), t.text3, 0.0);
    }
    if let Some(f) = found.filter(|_| open) {
        let mut list = Rect::new(full.x, card.bottom() - extra - 4.0, full.w, extra);
        ui.p.rect(list.take_top(1.0), t.border);
        list.take_top(5.0);
        for item in f.candidates.iter().take(FILES_SHOWN) {
            let mut line = list.take_top(20.0);
            let path = item.path.to_string_lossy();
            let (over, _) = ui.hit(line, Role::Row, &path, None, Action::Clean(Act::Reveal(item.path.to_path_buf())));
            ui.p.text(&size(item.bytes), line.take_right(84.0), theme::caption().digits(), t.text2, 1.0);
            ui.p.text(&path, line, theme::caption(), if over { t.accent_text } else { t.text }, 0.0);
        }
        let more = f.candidates.len() - listed;
        if more > 0 {
            let text = m.lang().tf(K::CleanupMoreFmt, &[count(more as u64).into()]);
            ui.p.text(&text, list.take_top(20.0), theme::caption(), t.text3, 0.0);
        }
    }
    r
}
