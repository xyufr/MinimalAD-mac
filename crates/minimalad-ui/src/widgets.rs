use crate::theme::{self, radius, space};
use crate::{Color, Font, Painter, Rect, Tokens, Weight};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    Button,
    Toggle,
    Tab,
    Row,
}

/// A place that reacts to the mouse, the keyboard and VoiceOver.
#[derive(Clone, Debug)]
pub struct Hit<A> {
    pub rect: Rect,
    pub role: Role,
    pub label: String,
    /// On or off, or whether a tab is chosen.
    pub on: Option<bool>,
    pub action: A,
}

/// What the pointer and the keyboard are doing while a page is drawn.
#[derive(Clone, Copy, Debug, Default)]
pub struct Input {
    pub pointer: Option<(f64, f64)>,
    pub down: bool,
    /// Index of the control with keyboard focus.
    pub focus: Option<usize>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Tone {
    #[default]
    Normal,
    Primary,
    Danger,
    /// No background until the pointer is over it.
    Quiet,
}

#[derive(Clone, Copy, Default)]
pub struct Button<'a> {
    pub text: &'a str,
    pub symbol: Option<&'static str>,
    pub tone: Tone,
    /// Spoken and shown as a tooltip when there is no text.
    pub hint: &'a str,
    pub disabled: bool,
    pub on: bool,
}

/// One pass over a page.
pub struct Ui<'a, A> {
    pub p: &'a Painter<'a>,
    pub t: &'a Tokens,
    pub input: Input,
    /// Only this part is visible. Rows outside of it need not be drawn.
    pub visible: Rect,
    pub hits: Vec<Hit<A>>,
    /// What the buttons without a text are for, also of those that are disabled.
    pub tips: Vec<(Rect, String)>,
}

impl<'a, A> Ui<'a, A> {
    pub fn new(p: &'a Painter<'a>, t: &'a Tokens, input: Input, visible: Rect) -> Self {
        Self { p, t, input, visible, hits: Vec::new(), tips: Vec::new() }
    }

    /// Registers a control. Returns whether the pointer is over it and whether it is pressed.
    pub fn hit(&mut self, rect: Rect, role: Role, label: &str, on: Option<bool>, action: A) -> (bool, bool) {
        let over = self.input.pointer.is_some_and(|p| rect.contains(p));
        if self.input.focus == Some(self.hits.len()) {
            self.p.border(rect.inset(-2.5, -2.5), radius::CONTROL + 2.5, 2.0, self.t.accent.alpha(0.75));
        }
        self.hits.push(Hit { rect, role, label: label.into(), on, action });
        (over, over && self.input.down)
    }

    pub fn button_width(&self, b: &Button) -> f64 {
        let icon = if b.symbol.is_some() { 16.0 } else { 0.0 };
        if b.text.is_empty() {
            return 28.0;
        }
        let gap = if icon > 0.0 { 5.0 } else { 0.0 };
        (self.p.text_width(b.text, theme::strong()) + icon + gap + 2.0 * space::M).ceil()
    }

    pub fn button(&mut self, r: Rect, b: Button, action: A) {
        let t = self.t;
        let label = if b.text.is_empty() { b.hint } else { b.text };
        if b.text.is_empty() && !b.hint.is_empty() {
            self.tips.push((r, b.hint.into()));
        }
        let (over, down) =
            if b.disabled { (false, false) } else { self.hit(r, Role::Button, label, b.on.then_some(true), action) };
        let (mut back, mut front) = match b.tone {
            _ if b.on => (t.accent, t.on_accent),
            Tone::Primary => (t.accent, t.on_accent),
            Tone::Normal => (t.control, t.control_text),
            Tone::Danger => (t.danger.alpha(0.12), t.danger),
            Tone::Quiet => (Color::CLEAR, t.text2),
        };
        if over {
            let shade = if t.dark { Color::rgb(0xFFFFFF) } else { Color::rgb(0) };
            back = if b.tone == Tone::Quiet && !b.on {
                shade.alpha(0.08)
            } else {
                back.mix(shade.alpha(back.parts()[3]), if down { 0.18 } else { 0.08 })
            };
        }
        if b.disabled {
            front = front.alpha(0.4);
            back = back.alpha(back.parts()[3] * 0.5);
        }
        self.p.fill(r, radius::CONTROL, back);
        let mut inner = r;
        if let Some(symbol) = b.symbol {
            if b.text.is_empty() {
                self.p.symbol(symbol, r, 12.0, Weight::Medium, front);
                return;
            }
            let gap = 5.0;
            let text = self.p.text_width(b.text, theme::strong());
            let left = ((r.w - text - 16.0 - gap) / 2.0).max(4.0);
            inner.take_left(left);
            self.p.symbol(symbol, inner.take_left(16.0), 11.5, Weight::Medium, front);
            inner.take_left(gap);
            self.p.text(b.text, inner, theme::strong(), front, 0.0);
        } else {
            self.p.text(b.text, inner.inset(4.0, 0.0), theme::strong(), front, 0.5);
        }
    }

    /// A row of choices of which one is active.
    pub fn segments<const N: usize>(&mut self, r: Rect, items: [(&str, bool, A); N]) {
        self.p.fill(r, radius::CONTROL + 1.0, self.t.track);
        let inner = r.inset(2.0, 2.0);
        for (cell, (text, on, action)) in inner.columns(N, 2.0).zip(items) {
            let (over, _) = self.hit(cell, Role::Tab, text, Some(on), action);
            let t = self.t;
            if on {
                self.p.fill(cell, radius::CONTROL - 1.0, t.accent);
            } else if over {
                self.p.fill(cell, radius::CONTROL - 1.0, t.card.alpha(0.6));
            }
            let font = Font::new(11.5, if on { Weight::Semibold } else { Weight::Regular });
            self.p.text(text, cell.inset(3.0, 0.0), font, if on { t.on_accent } else { t.text2 }, 0.5);
        }
    }

    /// A switch with its label to the left; the whole row is clickable.
    pub fn toggle(&mut self, mut r: Rect, label: &str, on: bool, action: A) {
        let (over, _) = self.hit(r, Role::Toggle, label, Some(on), action);
        let t = self.t;
        let cell = r.take_right(34.0);
        let pill = Rect::new(cell.x, cell.y + (cell.h - 18.0) / 2.0, 32.0, 18.0);
        let back = if on { t.accent } else { t.input_border };
        self.p.fill(pill, 9.0, if over { back.mix(t.text, 0.08) } else { back });
        let x = if on { pill.right() - 16.0 } else { pill.x + 2.0 };
        self.p.fill(Rect::new(x, pill.y + 2.0, 14.0, 14.0), 7.0, Color::rgb(0xFFFFFF));
        r.take_right(space::S);
        self.p.text(label, r, theme::body(), t.text, 0.0);
    }

    /// Only draws a check box; the caller registers the control.
    pub fn check_box(&self, r: Rect, on: bool, edge: Color) {
        let (x, y) = r.mid();
        let b = Rect::new(x - 6.5, y - 6.5, 13.0, 13.0);
        if on {
            self.p.fill(b, 3.5, self.t.accent);
            self.p.polyline(
                [(b.x + 3.0, b.y + 6.8), (b.x + 5.6, b.y + 9.4), (b.x + 10.0, b.y + 3.8)],
                1.7,
                self.t.on_accent,
            );
        } else {
            self.p.border(b, 3.5, 1.2, edge);
        }
    }

    /// Value with a button on each side.
    pub fn stepper(&mut self, mut r: Rect, label: &str, value: &str, less: Option<A>, more: Option<A>) {
        for (symbol, hint, action) in [("plus", "+", more), ("minus", "−", less)] {
            let cell = r.take_right(24.0);
            let button = Rect::new(cell.x, cell.y + (cell.h - 22.0) / 2.0, 24.0, 22.0);
            let hint = format!("{label} {hint}");
            let style = Button { symbol: Some(symbol), hint: &hint, disabled: action.is_none(), ..Default::default() };
            match action {
                Some(a) => {
                    self.button(button, style, a);
                    // Plus and minus explain themselves.
                    self.tips.pop();
                }
                None => {
                    self.p.fill(button, radius::CONTROL, self.t.control.alpha(0.5));
                    self.p.symbol(symbol, button, 12.0, Weight::Medium, self.t.control_text.alpha(0.4));
                }
            }
            if symbol == "plus" {
                let cell = r.take_right(58.0);
                self.p.text(value, cell, theme::number(), self.t.text, 0.5);
            }
        }
        r.take_right(space::S);
        self.p.text(label, r, theme::body(), self.t.text, 0.0);
    }

    pub fn card(&mut self, r: Rect) -> Rect {
        self.p.fill(r, radius::CARD, self.t.card);
        self.p.border(r, radius::CARD, 1.0, self.t.border);
        r.inset(space::M, space::M)
    }

    /// Returns the width.
    pub fn badge(&mut self, x: f64, y: f64, text: &str, (back, front): (Color, Color)) -> f64 {
        let font = Font::new(10.5, Weight::Semibold);
        let w = (self.p.text_width(text, font) + 12.0).ceil();
        let r = Rect::new(x, y, w, 17.0);
        self.p.fill(r, 8.5, back);
        self.p.text(text, r, font, front, 0.5);
        w
    }

    /// Wrapped text. Returns its height.
    pub fn paragraph(&mut self, x: f64, y: f64, w: f64, text: &str, font: Font, color: Color) -> f64 {
        let height = (font.size() * 1.4).ceil();
        let lines = self.p.wrap(text, w, font);
        for (i, line) in lines.iter().enumerate() {
            self.p.text(line, Rect::new(x, y + i as f64 * height, w, height), font, color, 0.0);
        }
        lines.len() as f64 * height
    }

    pub fn bar(&mut self, r: Rect, fraction: f64, color: Color) {
        self.p.fill(r, r.h / 2.0, self.t.track);
        let w = r.w * fraction.clamp(0.0, 1.0);
        if w > 0.5 {
            self.p.fill(Rect { w: w.max(r.h), ..r }, r.h / 2.0, color);
        }
    }
}
