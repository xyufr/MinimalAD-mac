//! Disk usage: volumes, the tree, large files, a map, file types, and what is marked for removal.
//! The page always fills the window; its lists scroll by themselves and only draw the rows that are visible.
use super::main_window::GAP;
use crate::{
    disk::{weight, Act, List, Row, State, View},
    model::{Action, Model},
};
use minimalad_core::{fmt, time, K};
use minimalad_disk::{extension_of, palette_index, treemap, SortColumn, Tree, NO_NODE};
use minimalad_ui::{theme, Button, Color, Font, Rect, Role, Tone, Ui, Weight};

pub const ROW: f64 = 24.0;
pub const MIN_HEIGHT: f64 = 540.0;
const VOL_ROW: f64 = 28.0;
const VOL_PAD: f64 = 4.0;
const SEARCH: f64 = 190.0;
const PALETTE: [u32; 16] = [
    0x9A7B4F, 0x8A93A5, 0x22B8A6, 0xF2994A, 0xB06CF0, 0xE95F7B, 0x5BB85C, 0xE3B341, 0x3FB6E8, 0xD96BC0, 0x7C83F7,
    0xA3B545, 0xEE7752, 0x2FA7A0, 0xC58A5C, 0x6FA8C9,
];
const FOLDER: Color = Color::rgb(0x4C8DF6);

/// Where the native search field lies.
pub fn search_rect(w: f64) -> Rect {
    Rect::new(w - 24.0 - SEARCH, 20.0, SEARCH, 24.0)
}

fn color(slot: usize) -> Color {
    Color::rgb(PALETTE[slot])
}

fn color_of(tree: &Tree, i: u32) -> Color {
    let dir = tree.node(i).is_some_and(|n| n.is_dir());
    if dir {
        FOLDER
    } else {
        color(palette_index(tree.extension(i)))
    }
}

fn act(a: Act) -> Action {
    Action::Disk(a)
}

fn clip(r: Rect, to: Rect) -> Option<Rect> {
    let (x, y) = (r.x.max(to.x), r.y.max(to.y));
    let (right, bottom) = (r.right().min(to.right()), r.bottom().min(to.bottom()));
    (right - x > 3.0 && bottom - y > 3.0).then(|| Rect::new(x, y, right - x, bottom - y))
}

fn title_of(tree: &Tree, i: u32) -> String {
    if i == Tree::ROOT {
        tree.root_path.rsplit('/').find(|p| !p.is_empty()).unwrap_or("/").into()
    } else {
        tree.name(i)
    }
}

pub fn draw(ui: &mut Ui<Action>, m: &Model, (w, h): (f64, f64)) -> f64 {
    let s = &m.disk;
    let vol_h = volumes_height(s.volumes.len());
    let h = h.max(MIN_HEIGHT + (vol_h - 46.0).max(0.0));
    let mut r = Rect::new(24.0, 20.0, w - 48.0, h - 36.0);
    let mut line = r.take_top(24.0);
    line.take_right(SEARCH + 12.0);
    ui.p.text(m.t(K::TabDiskUsage), line, theme::title(), ui.t.text, 0.0);
    r.take_top(10.0);
    toolbar(ui, m, r.take_top(28.0));
    r.take_top(10.0);
    if vol_h > 0.0 {
        volumes(ui, m, r.take_top(vol_h));
        r.take_top(10.0);
    }

    let tree = s.tree.as_ref().map(|t| t.read().unwrap());
    let Some(tree) = tree.as_deref() else {
        s.lists.iter().for_each(|l| l.place.set(Rect::default()));
        waiting(ui, m, r);
        return h;
    };
    if !s.marked.is_empty() {
        marks(ui, m, r.take_bottom(40.0));
        r.take_bottom(10.0);
    }
    details(ui, m, tree, r.take_bottom(72.0));
    r.take_bottom(10.0);
    if w > 640.0 {
        let side = r.take_right(204.0);
        r.take_right(GAP - 2.0);
        if s.show_issues {
            issues(ui, m, tree, side);
        } else {
            types(ui, m, tree, side);
        }
    }
    main_list(ui, m, tree, r);
    h
}

fn toolbar(ui: &mut Ui<Action>, m: &Model, mut r: Rect) {
    let s = &m.disk;
    let (text, symbol, action, tone) = match (&s.cancel, &s.tree) {
        (Some(_), _) => (K::DiskStop, "stop.fill", Act::Stop, Tone::Danger),
        (None, None) => (K::DiskScan, "play.fill", Act::Scan(None), Tone::Primary),
        (None, Some(_)) => (K::DiskRescan, "arrow.clockwise", Act::Scan(None), Tone::Normal),
    };
    let style = Button { text: m.t(text), symbol: Some(symbol), tone, disabled: s.removing, ..Default::default() };
    let width = ui.button_width(&style);
    ui.button(r.take_right(width), style, act(action));
    r.take_right(8.0);
    let issues = s.tree.as_ref().map_or(0, |t| t.read().unwrap().issue_count);
    if issues > 0 {
        let text = m.lang().tf(K::DiskScanIssuesFmt, &[issues.into()]);
        let style =
            Button { text: &text, symbol: Some("exclamationmark.triangle"), on: s.show_issues, ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(r.take_right(width), style, act(Act::Issues));
        r.take_right(8.0);
    }
    // The folder, which is also the menu for another one.
    let t = ui.t;
    let label = format!("{}: {}", m.t(K::DiskPlaces), s.target);
    let (over, _) = ui.hit(r, Role::Button, &label, None, act(Act::Places));
    ui.p.fill(r, theme::radius::CONTROL, t.input);
    ui.p.border(r, theme::radius::CONTROL, 1.0, if over { t.accent } else { t.input_border });
    let mut inner = r.inset(9.0, 0.0);
    ui.p.symbol("folder.fill", inner.take_left(18.0), 12.0, Weight::Medium, FOLDER);
    inner.take_left(6.0);
    ui.p.symbol("chevron.up.chevron.down", inner.take_right(12.0), 10.0, Weight::Medium, t.text2);
    ui.p.text(&s.target, inner, theme::body(), t.text, 0.0);
}

fn volumes_height(count: usize) -> f64 {
    if count == 0 {
        0.0
    } else {
        count as f64 * VOL_ROW + VOL_PAD * 2.0 + (count - 1) as f64
    }
}

fn volumes(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let volumes = &m.disk.volumes;
    if volumes.is_empty() {
        return;
    }
    let t = ui.t;
    ui.p.fill(r, theme::radius::CARD, t.card);
    ui.p.border(r, theme::radius::CARD, 1.0, t.border);

    let name_font = theme::strong();
    let text_font = theme::caption().digits();
    let labels: Vec<String> = volumes
        .iter()
        .map(|v| {
            let used = (v.total - v.available).max(0);
            let args = [fmt::file_size(used), fmt::file_size(v.total), fmt::file_size(v.available)].map(Into::into);
            m.lang().tf(K::DiskVolUsedFmt, &args)
        })
        .collect();

    let mut c = r.inset(6.0, VOL_PAD);
    let inner_w = c.w - 16.0;
    // Icon (18) + gap (6) + name + gap (10) + usage text + gap (12) + bar.
    let avail = (inner_w - 46.0).max(0.0);
    let max_text = labels.iter().map(|s| ui.p.text_width(s, text_font)).fold(0.0, f64::max).ceil() + 2.0;
    let max_name = volumes.iter().map(|v| ui.p.text_width(&v.name, name_font)).fold(0.0, f64::max).ceil() + 2.0;
    let text_col = max_text.min((avail - 60.0).max(0.0));
    let name_cap = (avail - text_col - 60.0).clamp(60.0, 180.0);
    let name_col = max_name.min(name_cap).min((avail - text_col).max(0.0));

    for (i, (v, text)) in volumes.iter().zip(&labels).enumerate() {
        if i > 0 {
            ui.p.rect(c.take_top(1.0).inset(6.0, 0.0), t.border);
        }
        let row = c.take_top(VOL_ROW);
        let (over, _) = ui.hit(row, Role::Button, &v.name, None, act(Act::Scan(Some(v.path.clone()))));
        if over {
            ui.p.fill(row.inset(0.0, 1.0), theme::radius::CONTROL, t.control.alpha(0.5));
        }
        let mut line = row.inset(8.0, 0.0);
        ui.p.symbol("internaldrive", line.take_left(18.0), 12.0, Weight::Medium, t.text2);
        line.take_left(6.0);
        ui.p.text(&v.name, line.take_left(name_col), name_font, t.text, 0.0);
        line.take_left(10.0);
        ui.p.text(text, line.take_left(text_col), text_font, t.text2, 0.0);
        line.take_left(12.0);
        if line.w >= 16.0 {
            let used = (v.total - v.available).max(0);
            let share = if v.total > 0 { used as f64 / v.total as f64 } else { 0.0 };
            let bar = Rect::new(line.x, line.y + (line.h - 6.0) / 2.0, line.w, 6.0);
            let level =
                if share > 0.9 { &m.config.performance.color_critical } else { &m.config.performance.color_low };
            ui.bar(bar, share, t.signal(level));
        }
    }
}

/// Before the first scan, and while one runs.
fn waiting(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let t = ui.t;
    let inner = ui.card(r);
    if m.disk.cancel.is_none() {
        let mut c = Rect::new(inner.x, inner.y + inner.h * 0.28, inner.w, 200.0);
        ui.p.symbol("internaldrive", c.take_top(56.0), 42.0, Weight::Regular, t.text3);
        c.take_top(10.0);
        ui.p.text(m.t(K::DiskEmptyHint), c.take_top(20.0), theme::body(), t.text2, 0.5);
        c.take_top(12.0);
        let style =
            Button { text: m.t(K::DiskScan), symbol: Some("play.fill"), tone: Tone::Primary, ..Default::default() };
        let w = ui.button_width(&style) + 20.0;
        let row = c.take_top(28.0);
        ui.button(Rect::new(row.x + (row.w - w) / 2.0, row.y, w, 28.0), style, act(Act::Scan(None)));
        return;
    }
    let mut c = inner.inset(8.0, 8.0);
    let p = m.disk.progress.clone().unwrap_or_default();
    let args = [
        (&m.disk.target).into(),
        fmt::grouped(p.files as i64).into(),
        fmt::grouped(p.folders as i64).into(),
        fmt::file_size(p.allocated).into(),
    ];
    ui.p.text(&m.lang().tf(K::DiskScanningFmt, &args), c.take_top(20.0), theme::strong(), t.text, 0.0);
    ui.p.text(&p.path, c.take_top(18.0), theme::caption(), t.text3, 0.0);
    c.take_top(10.0);
    // The largest folders so far, growing while the scan runs.
    let most = p.top.first().map_or(1, |f| f.1).max(1);
    for (name, size) in p.top.iter().take((c.h / 28.0) as usize) {
        let mut row = c.take_top(28.0);
        ui.p.text(name, row.take_left(row.w * 0.32), theme::body(), t.text, 0.0);
        ui.p.text(&fmt::file_size(*size), row.take_right(84.0), theme::number(), t.text2, 1.0);
        row.take_right(12.0);
        ui.bar(Rect::new(row.x + 8.0, row.y + 10.0, row.w - 8.0, 8.0), *size as f64 / most as f64, FOLDER);
    }
}

/// Draws the rows of a list that can be seen.
fn scrolled(
    ui: &mut Ui<Action>,
    list: &List,
    place: Rect,
    count: usize,
    mut row: impl FnMut(&mut Ui<Action>, usize, Rect),
) {
    let content = count as f64 * ROW;
    list.place.set(place);
    list.content.set(content);
    // The list may have become shorter.
    let offset = list.offset.get().min((content - place.h).max(0.0));
    list.offset.set(offset);
    let first = (offset / ROW) as usize;
    let last = (((offset + place.h) / ROW).ceil() as usize).min(count);
    let p = ui.p;
    p.clipped(place, 0.0, || {
        for i in first..last {
            row(ui, i, Rect::new(place.x, place.y + i as f64 * ROW - offset, place.w, ROW));
        }
    });
    if content > place.h {
        let size = (place.h * place.h / content).max(24.0);
        let at = offset / (content - place.h) * (place.h - size);
        ui.p.fill(Rect::new(place.right() - 5.0, place.y + at, 4.0, size), 2.0, ui.t.text3.alpha(0.5));
    }
}

fn main_list(ui: &mut Ui<Action>, m: &Model, tree: &Tree, r: Rect) {
    let s = &m.disk;
    let mut c = ui.card(r);
    let mut head = c.take_top(26.0);
    let tabs = head.take_left((head.w * 0.56).min(300.0));
    let tab = |v, key| (m.t(key), s.view == v, act(Act::View(v)));
    ui.segments(
        tabs,
        [tab(View::Tree, K::DiskViewTree), tab(View::Files, K::DiskViewFiles), tab(View::Map, K::DiskTreemap)],
    );
    head.take_left(10.0);
    let folder = s.shown_folder(tree);
    if s.view != View::Tree && folder != Tree::ROOT {
        let up = tree.node(folder).map_or(Tree::ROOT, |n| if n.parent == NO_NODE { Tree::ROOT } else { n.parent });
        let style = Button { symbol: Some("arrow.up"), hint: m.t(K::DiskUp), ..Default::default() };
        ui.button(head.take_right(28.0), style, act(Act::Scope(up)));
        head.take_right(8.0);
    }
    if let Some(ext) = s.ext.as_ref().filter(|_| s.view == View::Files) {
        let name = if ext.is_empty() { m.t(K::DiskNoExtDisplay) } else { ext };
        let text = m.lang().tf(K::DiskFilterExtFmt, &[name.into()]);
        let style = Button { text: &text, symbol: Some("xmark"), on: true, ..Default::default() };
        let w = ui.button_width(&style).min(head.w);
        ui.button(head.take_right(w), style, act(Act::Type(None)));
        head.take_right(8.0);
    }
    if head.w > 40.0 {
        let scope = m.lang().tf(K::DiskScopeFmt, &[title_of(tree, folder).into()]);
        ui.p.text(&scope, head, theme::caption(), ui.t.text2, 1.0);
    }
    c.take_top(8.0);
    // Lists reach the edges of the card.
    let c = Rect::new(r.x + 6.0, c.y, r.w - 12.0, r.bottom() - 6.0 - c.y);
    match s.view {
        View::Tree => tree_list(ui, m, tree, c),
        View::Files => file_list(ui, m, tree, c),
        View::Map => map(ui, s, tree, folder, c),
    }
}

/// Columns that fit, from the right.
fn columns(w: f64) -> Vec<(SortColumn, K, f64)> {
    let all = [
        (SortColumn::Allocated, K::DiskColAllocated, 82.0),
        (SortColumn::ParentPercent, K::DiskColParentPct, 104.0),
        (SortColumn::Size, K::DiskColSize, 78.0),
        (SortColumn::Items, K::DiskColItems, 66.0),
        (SortColumn::Files, K::DiskColFiles, 66.0),
        (SortColumn::Folders, K::DiskColFolders, 70.0),
    ];
    let mut left = w - 190.0;
    let fits = |c: &(SortColumn, K, f64)| {
        left -= c.2;
        left >= 0.0
    };
    all.into_iter().take_while(fits).collect()
}

fn small() -> Font {
    Font::new(10.0, Weight::Semibold)
}

fn header(ui: &mut Ui<Action>, m: &Model, r: Rect, column: SortColumn, title: &str, align: f64) {
    let on = m.disk.sort == column;
    let (over, _) = ui.hit(r.inset(1.0, 1.0), Role::Button, title, on.then_some(true), act(Act::Sort(column)));
    let color = if on { ui.t.accent_text } else { ui.t.text3 };
    if over {
        ui.p.fill(r.inset(1.0, 1.0), 4.0, ui.t.control.alpha(0.6));
    }
    let arrow = if m.disk.ascending { " ↑" } else { " ↓" };
    let text = if on { format!("{title}{arrow}") } else { title.into() };
    ui.p.text(&text, r.inset(4.0, 0.0), small(), color, align);
}

fn nothing(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    ui.p.text(m.t(K::DiskNoMatches), Rect { h: r.h.min(120.0), ..r }, theme::body(), ui.t.text2, 0.5);
}

fn tree_list(ui: &mut Ui<Action>, m: &Model, tree: &Tree, mut r: Rect) {
    let s = &m.disk;
    let mut head = r.take_top(22.0);
    head.take_right(8.0);
    let columns = columns(head.w);
    for (column, title, w) in &columns {
        header(ui, m, head.take_right(*w), *column, m.t(*title), 1.0);
    }
    head.take_left(24.0);
    header(ui, m, head, SortColumn::Name, m.t(K::DiskColName), 0.0);
    ui.p.rect(Rect::new(r.x, r.y, r.w, 1.0), ui.t.border);
    r.take_top(2.0);
    if s.rows.is_empty() {
        s.lists[0].place.set(Rect::default());
        return nothing(ui, m, r);
    }
    scrolled(ui, &s.lists[0], r, s.rows.len(), |ui, i, row| tree_row(ui, m, tree, s.rows[i], row, r, &columns));
}

fn mark_box(ui: &mut Ui<Action>, m: &Model, i: u32, name: &str, cell: Rect, place: Rect) {
    if m.disk.is_protected(i) {
        return;
    }
    let on = m.disk.marked.contains(&i);
    if let Some(hit) = clip(cell, place) {
        let label = m.lang().tf(K::DiskSelectFmt, &[name.into()]);
        let (over, _) = ui.hit(hit, Role::Toggle, &label, Some(on), act(Act::Mark(i)));
        let edge = if over { ui.t.accent } else { ui.t.text3.alpha(0.55) };
        ui.check_box(cell, on, edge);
    }
}

fn select(ui: &mut Ui<Action>, m: &Model, i: u32, name: &str, cell: Rect, row: Rect, place: Rect) {
    let on = m.disk.selected == i;
    let Some(hit) = clip(cell, place) else { return };
    let (over, _) = ui.hit(hit, Role::Row, name, Some(on), act(Act::Select(i)));
    if on || over {
        let color = if on { ui.t.selected } else { ui.t.control.alpha(0.5) };
        ui.p.fill(row.inset(1.0, 1.0), 5.0, color);
    }
}

fn tree_row(
    ui: &mut Ui<Action>,
    m: &Model,
    tree: &Tree,
    item: Row,
    row: Rect,
    place: Rect,
    columns: &[(SortColumn, K, f64)],
) {
    let t = ui.t;
    let i = item.node;
    let indent = (f64::from(item.depth) * 14.0).min(place.w * 0.3);
    let mut r = row;
    r.take_right(8.0);
    if item.more > 0 {
        r.take_left(42.0 + indent);
        let text = m.lang().tf(K::DiskShowMoreFmt, &[fmt::grouped(item.more as i64).into()]);
        if let Some(hit) = clip(r, place) {
            ui.hit(hit, Role::Button, &text, None, act(Act::ShowAll(i)));
        }
        ui.p.text(&text, r, theme::strong(), t.accent_text, 0.0);
        return;
    }
    let Some(n) = tree.node(i) else { return };
    let name = tree.name(i);
    let check = r.take_left(22.0);
    r.take_left(indent);
    let arrow = r.take_left(18.0);
    select(ui, m, i, &name, r, row, place);
    mark_box(ui, m, i, &name, check, place);
    if n.is_dir() && n.first_child != NO_NODE {
        let open = m.disk.is_expanded(i);
        if let Some(hit) = clip(arrow, place) {
            let label = m.lang().tf(K::DiskExpand, &[(&name).into()]);
            ui.hit(hit, Role::Toggle, &label, Some(open), act(Act::Expand(i)));
        }
        let symbol = if open { "chevron.down" } else { "chevron.right" };
        ui.p.symbol(symbol, arrow, 9.0, Weight::Semibold, t.text2);
    }
    for (column, _, w) in columns {
        let cell = r.take_right(*w).inset(4.0, 0.0);
        let text = match column {
            SortColumn::Allocated => fmt::file_size(n.allocated),
            SortColumn::Size => fmt::file_size(n.size),
            SortColumn::ParentPercent => {
                let share = tree.parent_percent(i);
                let mut cell = cell;
                ui.p.text(&format!("{share:.1}%"), cell.take_right(42.0), theme::caption(), t.text2, 1.0);
                cell.take_right(4.0);
                let bar = Rect::new(cell.x, cell.y + (ROW - 5.0) / 2.0, cell.w, 5.0);
                ui.bar(bar, share / 100.0, color_of(tree, i));
                continue;
            }
            _ if !n.is_dir() => continue,
            SortColumn::Items => fmt::grouped(n.items() as i64),
            SortColumn::Files => fmt::grouped(i64::from(n.files)),
            _ => fmt::grouped(i64::from(n.folders)),
        };
        let strong = *column == SortColumn::Allocated;
        ui.p.text(&text, cell, theme::caption().digits(), if strong { t.text } else { t.text2 }, 1.0);
    }
    let symbol = if n.is_dir() { "folder.fill" } else { "doc.fill" };
    ui.p.symbol(symbol, r.take_left(16.0), 11.0, Weight::Regular, color_of(tree, i));
    r.take_left(5.0);
    ui.p.text(&name, r, theme::body(), if m.disk.selected == i { t.selected_text } else { t.text }, 0.0);
}

fn file_list(ui: &mut Ui<Action>, m: &Model, tree: &Tree, r: Rect) {
    let s = &m.disk;
    let files: Vec<u32> = s.files.iter().copied().filter(|&i| tree.node(i).is_some()).collect();
    if files.is_empty() {
        s.lists[0].place.set(Rect::default());
        return nothing(ui, m, r);
    }
    let folder = s.shown_folder(tree);
    scrolled(ui, &s.lists[0], r, files.len(), |ui, at, row| {
        let i = files[at];
        let t = ui.t;
        let name = tree.name(i);
        let mut c = row;
        c.take_right(8.0);
        let check = c.take_left(22.0);
        select(ui, m, i, &name, c, row, r);
        mark_box(ui, m, i, &name, check, r);
        c.take_left(4.0);
        ui.p.symbol("doc.fill", c.take_left(16.0), 11.0, Weight::Regular, color_of(tree, i));
        c.take_left(5.0);
        ui.p.text(&fmt::file_size(weight(tree, i)), c.take_right(82.0), theme::strong().digits(), t.text, 1.0);
        c.take_right(10.0);
        let width = ui.p.text_width(&name, theme::body()).min(c.w * 0.62);
        ui.p.text(&name, c.take_left(width + 1.0), theme::body(), t.text, 0.0);
        c.take_left(10.0);
        let place = tree.relative_path(tree.node(i).map_or(Tree::ROOT, |n| n.parent), folder);
        ui.p.text(&place, c, theme::caption(), t.text3, 0.0);
    });
}

/// Rectangles in proportion to size, folders with their contents inside.
fn map(ui: &mut Ui<Action>, s: &State, tree: &Tree, folder: u32, r: Rect) {
    const MOST: usize = 900;
    const HEAD: f64 = 17.0;
    s.lists[0].place.set(Rect::default());
    let r = r.inset(4.0, 2.0);
    let t = ui.t;
    let mut left = MOST;
    let mut stack = vec![(folder, r, 0)];
    while let Some((parent, area, depth)) = stack.pop() {
        let mut children = tree.sorted_children(parent, SortColumn::Allocated, false);
        // What would be smaller than a few points cannot be seen or clicked.
        let whole: f64 = children.iter().map(|&c| weight(tree, c) as f64).sum();
        let smallest = whole * 40.0 / (area.w * area.h).max(1.0);
        children.retain(|&c| weight(tree, c) as f64 > smallest);
        children.truncate(left);
        left -= children.len();
        let weights: Vec<f64> = children.iter().map(|&c| weight(tree, c) as f64).collect();
        // The layout fills the area; what was left out stays empty.
        let shown = weights.iter().sum::<f64>() / whole.max(1.0);
        let area =
            if area.w > area.h { Rect { w: area.w * shown, ..area } } else { Rect { h: area.h * shown, ..area } };
        for (&i, [x, y, w, h]) in children.iter().zip(treemap::layout(&weights, [area.x, area.y, area.w, area.h])) {
            let cell = Rect::new(x + 0.75, y + 0.75, w - 1.5, h - 1.5);
            if cell.w < 3.0 || cell.h < 3.0 {
                continue;
            }
            let dir = tree.node(i).is_some_and(|n| n.is_dir());
            let nested = dir && cell.w > 64.0 && cell.h > 48.0 && depth < 4;
            let base = color_of(tree, i);
            let back = if nested { t.card.mix(base, 0.16 + 0.05 * f64::from(depth)) } else { tile(t, base) };
            ui.p.fill(cell, 3.0, back);
            let name = tree.name(i);
            let grip = if nested { Rect { h: HEAD, ..cell } } else { cell };
            let on = s.selected == i;
            if cell.w > 14.0 && cell.h > 10.0 {
                let label = format!("{name}, {}", fmt::file_size(weight(tree, i)));
                let (over, _) = ui.hit(grip, Role::Row, &label, Some(on), act(Act::Select(i)));
                if over && !on {
                    ui.p.border(cell, 3.0, 1.5, t.text2);
                }
            }
            if on {
                ui.p.border(cell, 3.0, 2.0, t.accent_text);
            }
            if cell.w > 42.0 && cell.h > 15.0 {
                let mut text = cell.inset(5.0, 1.0);
                ui.p.text(&name, text.take_top(15.0), Font::new(10.5, Weight::Semibold), t.text, 0.0);
                if !nested && text.h > 14.0 {
                    let size = fmt::file_size(weight(tree, i));
                    ui.p.text(&size, text.take_top(13.0), Font::new(10.0, Weight::Regular), t.text, 0.0);
                }
            }
            if nested && left > 0 {
                let inner = Rect::new(cell.x + 3.0, cell.y + HEAD, cell.w - 6.0, cell.h - HEAD - 3.0);
                stack.push((i, inner, depth + 1));
            }
        }
    }
}

/// A file's color, soft enough for text on it.
pub fn tile(t: &theme::Tokens, base: Color) -> Color {
    t.card.mix(base, if t.dark { 0.42 } else { 0.5 })
}

fn types(ui: &mut Ui<Action>, m: &Model, tree: &Tree, r: Rect) {
    let s = &m.disk;
    let mut c = ui.card(r);
    let head = c.take_top(26.0);
    ui.p.text(m.t(K::DiskFileTypes), head, small(), ui.t.text3, 0.0);
    c.take_top(4.0);
    let place = Rect::new(r.x + 6.0, c.y, r.w - 12.0, r.bottom() - 6.0 - c.y);
    let whole: i64 = weight(tree, s.shown_folder(tree)).max(1);
    scrolled(ui, &s.lists[1], place, s.types.len(), |ui, i, row| {
        let t = ui.t;
        let kind = &s.types[i];
        let on = s.ext.as_ref() == Some(&kind.ext);
        let name = if kind.ext.is_empty() { m.t(K::DiskNoExtDisplay) } else { &kind.ext };
        if let Some(hit) = clip(row, place) {
            let (over, _) = ui.hit(hit, Role::Row, name, Some(on), act(Act::Type(Some(kind.ext.clone()))));
            if on || over {
                let color = if on { t.selected } else { t.control.alpha(0.5) };
                ui.p.fill(row.inset(1.0, 1.0), 5.0, color);
            }
        }
        let mut c = row.inset(8.0, 0.0);
        c.take_right(4.0);
        let dot = c.take_left(9.0);
        ui.p.fill(Rect::new(dot.x, dot.y + 7.5, 9.0, 9.0), 2.5, color(palette_index(&kind.ext)));
        c.take_left(7.0);
        ui.p.text(&fmt::file_size(kind.allocated), c.take_right(66.0), theme::caption().digits(), t.text, 1.0);
        let share = kind.allocated as f64 / whole as f64;
        let text = format!("{:.0}%", share * 100.0);
        ui.p.text(&text, c.take_right(32.0), theme::caption().digits(), t.text3, 1.0);
        ui.p.text(name, c, theme::body(), t.text, 0.0);
    });
}

fn issues(ui: &mut Ui<Action>, m: &Model, tree: &Tree, r: Rect) {
    let mut c = ui.card(r);
    let t = ui.t;
    ui.p.text(m.t(K::DiskScanIssuesTitle), c.take_top(26.0), theme::heading(), t.text, 0.0);
    let used = ui.paragraph(c.x, c.y, c.w, m.t(K::DiskScanIssuesHint), theme::caption(), t.text2);
    c.take_top(used + 8.0);
    let style = Button { text: m.t(K::ShotPermOpenSettings), tone: Tone::Primary, ..Default::default() };
    ui.button(c.take_top(26.0), style, act(Act::FullDiskAccess));
    c.take_top(8.0);
    let place = Rect::new(r.x + 6.0, c.y, r.w - 12.0, r.bottom() - 6.0 - c.y);
    scrolled(ui, &m.disk.lists[1], place, tree.issues.len(), |ui, i, row| {
        let issue = &tree.issues[i];
        ui.p.text(&issue.path, row.inset(8.0, 0.0), theme::caption(), if issue.denied { t.text2 } else { t.text }, 0.0);
    });
}

fn details(ui: &mut Ui<Action>, m: &Model, tree: &Tree, r: Rect) {
    let s = &m.disk;
    let i = if tree.node(s.selected).is_some() { s.selected } else { Tree::ROOT };
    let Some(n) = tree.node(i) else { return };
    let t = ui.t;
    let mut c = ui.card(r).inset(2.0, -4.0);
    let mut top = c.take_top(26.0);
    let busy = s.is_busy();
    let protected = s.is_protected(i);
    let mut buttons = vec![
        ("trash", K::DiskMoveToTrash, Act::Trash(Some(i)), busy || protected),
        ("trash.slash", K::DiskDeletePermanently, Act::Erase(Some(i)), busy || protected),
        ("doc.on.doc", K::DiskCopyPath, Act::CopyPath(i), false),
        ("magnifyingglass", K::DiskReveal, Act::Reveal(i), false),
    ];
    if n.is_dir() {
        buttons.push(("arrow.clockwise", K::DiskRescanFolder, Act::RescanFolder(i), busy));
    }
    if s.view != View::Tree && i != Tree::ROOT {
        buttons.push(("list.bullet.indent", K::DiskLocateInTree, Act::Locate(i), false));
    }
    for (symbol, hint, action, disabled) in buttons {
        let style = Button { symbol: Some(symbol), hint: m.t(hint), disabled, ..Default::default() };
        ui.button(top.take_right(28.0).inset(0.0, 1.0), style, act(action));
        top.take_right(6.0);
    }
    ui.p.text(&title_of(tree, i), top, theme::heading(), t.text, 0.0);
    let path = if protected && i != Tree::ROOT { m.t(K::DiskProtectedHint).into() } else { tree.path(i) };
    ui.p.text(&path, c.take_top(17.0), theme::caption(), t.text2, 0.0);
    let mut facts = vec![(K::DiskColAllocated, fmt::file_size(n.allocated)), (K::DiskColSize, fmt::file_size(n.size))];
    if n.is_dir() {
        facts.push((K::DiskColFiles, fmt::grouped(i64::from(n.files))));
        facts.push((K::DiskColFolders, fmt::grouped(i64::from(n.folders))));
    } else {
        let ext = extension_of(&tree.name(i));
        facts.push((K::DiskColType, if ext.is_empty() { m.t(K::DiskNoExtType).into() } else { ext }));
    }
    if n.modified > 0 {
        facts.push((K::DiskModifiedAt, time::local_date_time(f64::from(n.modified))));
    }
    let mut line = c.take_top(18.0);
    for (key, value) in facts {
        for (text, font, color) in [(m.t(key), small(), t.text3), (&value, theme::strong().digits(), t.text)] {
            let w = ui.p.text_width(text, font).ceil() + 1.0;
            if w > line.w {
                return;
            }
            ui.p.text(text, line.take_left(w), font, color, 0.0);
            line.take_left(5.0);
        }
        line.take_left(11.0);
    }
}

fn marks(ui: &mut Ui<Action>, m: &Model, r: Rect) {
    let t = ui.t;
    ui.p.fill(r, theme::radius::CARD, t.selected);
    let mut c = r.inset(12.0, 7.0);
    let disabled = m.disk.is_busy();
    let args = [m.disk.marked.len().into(), fmt::file_size(m.disk.marked_size()).into()];
    let summary = m.lang().tf(K::DiskQueueSummaryFmt, &args);
    // How much is marked matters more than the label of the second button.
    let labels = [K::DiskMoveToTrash, K::DiskDeletePermanently, K::DiskQueueClear];
    let labels: f64 = labels.iter().map(|&k| ui.p.text_width(m.t(k), theme::strong()) + 56.0).sum();
    let narrow = labels + ui.p.text_width(&summary, theme::strong()) > c.w;
    for (key, symbol, action, tone) in [
        (K::DiskMoveToTrash, Some("trash"), Act::Trash(None), Tone::Primary),
        (K::DiskDeletePermanently, Some("trash.slash"), Act::Erase(None), Tone::Normal),
        (K::DiskQueueClear, None, Act::ClearMarks, Tone::Normal),
    ] {
        let text = if narrow && key == K::DiskDeletePermanently { "" } else { m.t(key) };
        let style = Button { text, symbol, tone, disabled, hint: m.t(key), ..Default::default() };
        let w = if text.is_empty() { 30.0 } else { ui.button_width(&style) };
        ui.button(c.take_right(w), style, act(action));
        c.take_right(8.0);
    }
    ui.p.text(&summary, c, theme::strong(), t.selected_text, 0.0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_on_tiles_is_readable() {
        for t in [&theme::LIGHT, &theme::SUNNY, &theme::DARK] {
            for slot in 0..PALETTE.len() {
                let c = t.text.contrast(tile(t, color(slot)));
                assert!(c >= 4.5, "slot {slot} dark {}: {c:.2}", t.dark);
            }
        }
    }
}
