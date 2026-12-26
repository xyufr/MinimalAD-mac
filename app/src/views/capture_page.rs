//! Settings for screenshots and recordings.
use super::main_window::{section, title, GAP};
use crate::model::{Action, Folder, Model, Slot};
use minimalad_config::save_folder;
use minimalad_core::{Hotkey, K};
use minimalad_platform_macos::permission::Permission;
use minimalad_ui::{theme, Button, Rect, Role, Tone, Ui};

pub fn draw(ui: &mut Ui<Action>, m: &Model, w: f64) -> f64 {
    let mut r = title(ui, w, m.t(K::ShotSettingsTitle), m.t(K::ShotFeaturesSummary));
    let mut line = r.take_top(32.0);
    let (record, symbol) =
        if m.recording { (K::MenuRecordStop, "stop.circle") } else { (K::MenuRecord, "record.circle") };
    for (key, symbol, action, tone) in [
        (K::MenuScreenshot, "camera.viewfinder", Action::Screenshot, Tone::Primary),
        (record, symbol, Action::Record, Tone::Normal),
    ] {
        let style = Button { text: m.t(key), symbol: Some(symbol), tone, ..Default::default() };
        let w = ui.button_width(&style) + 12.0;
        ui.button(line.take_left(w), style, action);
        line.take_left(10.0);
    }
    r.take_top(GAP);
    r = hotkeys(ui, m, r);
    r = folders(ui, m, r);
    r = permissions(ui, m, r);
    r.y + 20.0 - GAP
}

fn hotkeys(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let hint = m.t(K::ShotHotkeyHint);
    let lines = ui.p.wrap(hint, r.w - 32.0, theme::caption()).len() as f64 * 16.0;
    let (mut r, rest) = section(ui, r, m.t(K::HotkeysTitle), lines + 8.0 + 2.0 * 54.0 + 26.0);
    let used = ui.paragraph(r.x, r.y, r.w, hint, theme::caption(), ui.t.text2);
    r.take_top(used + 8.0);
    let rows = [
        (Slot::Screenshot, K::ShotHotkeyLabel, K::ShotHotkeyDefault, Hotkey::SCREENSHOT, K::ShotHotkeyF1, Hotkey::F1),
        (
            Slot::Recording,
            K::RecordHotkeyLabel,
            K::RecordHotkeyDefault,
            Hotkey::RECORDING,
            K::RecordHotkeyCtrlF1,
            Hotkey::CTRL_F1,
        ),
    ];
    for (slot, label, reset, default, preset, other) in rows {
        let mut row = r.take_top(30.0);
        for (key, hotkey) in [(preset, other), (reset, default)] {
            let style = Button { text: m.t(key), disabled: m.hotkey(slot) == hotkey, ..Default::default() };
            let w = ui.button_width(&style);
            ui.button(row.take_right(w).inset(0.0, 2.0), style, Action::SetHotkey(slot, hotkey));
            row.take_right(8.0);
        }
        let field = row.take_right(132.0).inset(0.0, 2.0);
        let waiting = m.recording_hotkey == Some(slot);
        let (over, _) = ui.hit(field, Role::Button, m.t(label), None, Action::RecordHotkey(slot));
        let t = ui.t;
        ui.p.fill(field, theme::radius::CONTROL, t.input);
        let edge = if waiting { t.accent } else { t.input_border };
        ui.p.border(field, theme::radius::CONTROL, if waiting || over { 1.5 } else { 1.0 }, edge);
        let text = if waiting { m.t(K::ShotHotkeyClickToRecord).into() } else { m.hotkey(slot).display() };
        let color = if waiting { t.accent_text } else { t.text };
        ui.p.text(&text, field.inset(6.0, 0.0), theme::strong(), color, 0.5);
        ui.p.text(m.t(label), row, theme::body(), t.text, 0.0);
        let line = r.take_top(24.0);
        if let Some((_, note)) = m.hotkey_note.filter(|(s, _)| *s == slot) {
            ui.p.text(m.t(note), line, theme::caption(), t.danger, 0.0);
        }
    }
    let on = m.config.screenshot_select_active_window;
    ui.toggle(r.take_top(26.0), m.t(K::ShotSelectWindow), on, Action::ActiveWindow(!on));
    rest
}

fn folders(ui: &mut Ui<Action>, m: &Model, r: Rect) -> Rect {
    let hint = m.t(K::SaveFolderHint);
    let lines = ui.p.wrap(hint, r.w - 32.0, theme::caption()).len() as f64 * 16.0;
    let (mut r, rest) = section(ui, r, m.t(K::SaveFolderTitle), lines + 6.0 + 2.0 * 44.0);
    let used = ui.paragraph(r.x, r.y, r.w, hint, theme::caption(), ui.t.text2);
    r.take_top(used + 6.0);
    for (folder, label, path) in [
        (Folder::Screenshots, K::SaveFolderScreenshots, &m.config.screenshot_save_folder),
        (Folder::Recordings, K::SaveFolderRecordings, &m.config.recording_save_folder),
    ] {
        let mut row = r.take_top(44.0);
        for (key, action, disabled) in [
            (K::SaveFolderDefault, Action::DefaultFolder(folder), path.is_none()),
            (K::SaveFolderChange, Action::ChooseFolder(folder), false),
        ] {
            let style = Button { text: m.t(key), disabled, ..Default::default() };
            let w = ui.button_width(&style);
            ui.button(row.take_right(w).inset(0.0, 9.0), style, action);
            row.take_right(8.0);
        }
        let mut row = row.inset(0.0, 5.0);
        ui.p.text(m.t(label), row.take_top(18.0), theme::body(), ui.t.text, 0.0);
        let path = save_folder::chosen(path.as_deref());
        ui.p.text(&path.to_string_lossy(), row, theme::caption(), ui.t.text2, 0.0);
    }
    rest
}

fn permissions(ui: &mut Ui<Action>, m: &Model, mut r: Rect) -> Rect {
    let cards = [
        (Permission::ScreenRecording, m.screen_allowed, K::ShotPermTitle, K::ShotPermGranted, K::ShotPermDenied),
        (
            Permission::Accessibility,
            m.accessibility_allowed,
            K::ShotAxPermTitle,
            K::ShotAxPermGranted,
            K::ShotAxPermDenied,
        ),
    ];
    let line = r.take_top(112.0);
    for (cell, (kind, granted, title, yes, no)) in line.columns(2, GAP).zip(cards) {
        let mut c = ui.card(cell).inset(4.0, 0.0);
        ui.p.text(m.t(title), c.take_top(18.0), theme::heading(), ui.t.text, 0.0);
        c.take_top(4.0);
        let mut state = c.take_top(20.0);
        let t = ui.t;
        let (symbol, color) = if granted {
            ("checkmark.circle.fill", t.signal(&m.config.performance.color_low))
        } else {
            ("exclamationmark.circle", t.signal(&m.config.performance.color_high))
        };
        ui.p.symbol(symbol, state.take_left(16.0), 12.0, minimalad_ui::Weight::Medium, color);
        state.take_left(6.0);
        ui.p.text(m.t(if granted { yes } else { no }), state, theme::caption(), t.text2, 0.0);
        c.take_top(8.0);
        let mut buttons = c.take_top(28.0);
        if !granted {
            let style = Button { text: m.t(K::ShotPermRequest), tone: Tone::Primary, ..Default::default() };
            let w = ui.button_width(&style).min(buttons.w * 0.48);
            ui.button(buttons.take_left(w), style, Action::AskPermission(kind));
            buttons.take_left(8.0);
        }
        let style = Button { text: m.t(K::ShotPermOpenSettings), ..Default::default() };
        let w = ui.button_width(&style).min(buttons.w);
        ui.button(buttons.take_left(w), style, Action::PermissionSettings(kind));
    }
    r.take_top(GAP);
    r
}
