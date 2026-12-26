//! Drawing on a Core Graphics context with the origin at the top left. Text is laid out by Core Text and cached,
//! symbols come from SF Symbols. The same code draws into a view and into a bitmap.
mod bitmap;
mod painter;
mod text;

pub use bitmap::Bitmap;
pub use painter::Painter;
pub use text::{Font, Weight};

/// sRGB color as `0xRRGGBBAA`.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct Color(pub u32);

impl Color {
    pub const CLEAR: Self = Self(0);

    pub const fn rgb(hex: u32) -> Self {
        Self(hex << 8 | 0xFF)
    }

    /// Reads `#RRGGBB`.
    pub fn parse(text: &str) -> Option<Self> {
        let hex = text.strip_prefix('#')?;
        (hex.len() == 6).then(|| u32::from_str_radix(hex, 16).ok()).flatten().map(Self::rgb)
    }

    pub const fn alpha(self, alpha: f64) -> Self {
        Self(self.0 & 0xFFFF_FF00 | (alpha * 255.0) as u32)
    }

    pub fn parts(self) -> [f64; 4] {
        self.0.to_be_bytes().map(|b| f64::from(b) / 255.0)
    }

    /// Mixes in `amount` (0 to 1) of another color.
    pub fn mix(self, other: Self, amount: f64) -> Self {
        let (a, b) = (self.0.to_be_bytes(), other.0.to_be_bytes());
        Self(u32::from_be_bytes(std::array::from_fn(|i| {
            (f64::from(a[i]) + (f64::from(b[i]) - f64::from(a[i])) * amount).round() as u8
        })))
    }

    pub fn luminance(self) -> f64 {
        let [r, g, b, _] = self.parts();
        0.299 * r + 0.587 * g + 0.114 * b
    }

    /// WCAG contrast ratio, from 1 to 21.
    pub fn contrast(self, other: Self) -> f64 {
        let light = |c: Self| {
            let linear = |v: f64| if v <= 0.040_45 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) };
            let [r, g, b, _] = c.parts();
            0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) + 0.05
        };
        let (a, b) = (light(self), light(other));
        a.max(b) / a.min(b)
    }
}

#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    pub const fn new(x: f64, y: f64, w: f64, h: f64) -> Self {
        Self { x, y, w, h }
    }
    pub fn right(self) -> f64 {
        self.x + self.w
    }
    pub fn bottom(self) -> f64 {
        self.y + self.h
    }
    pub fn mid(self) -> (f64, f64) {
        (self.x + self.w / 2.0, self.y + self.h / 2.0)
    }
    pub fn contains(self, (x, y): (f64, f64)) -> bool {
        x >= self.x && x < self.right() && y >= self.y && y < self.bottom()
    }
    pub fn intersects(self, o: Self) -> bool {
        self.x < o.right() && o.x < self.right() && self.y < o.bottom() && o.y < self.bottom()
    }
    pub fn inset(self, dx: f64, dy: f64) -> Self {
        Self::new(self.x + dx, self.y + dy, (self.w - 2.0 * dx).max(0.0), (self.h - 2.0 * dy).max(0.0))
    }
    /// Cuts a strip off the left side; returns it and keeps the rest.
    pub fn take_left(&mut self, w: f64) -> Self {
        let cut = Self { w, ..*self };
        self.x += w;
        self.w -= w;
        cut
    }
    pub fn take_right(&mut self, w: f64) -> Self {
        self.w -= w;
        Self { x: self.right(), w, ..*self }
    }
    pub fn take_bottom(&mut self, h: f64) -> Self {
        self.h -= h;
        Self { y: self.y + self.h, h, ..*self }
    }
    pub fn take_top(&mut self, h: f64) -> Self {
        let cut = Self { h, ..*self };
        self.y += h;
        self.h -= h;
        cut
    }
    /// `count` equal columns with `gap` between them.
    pub fn columns(self, count: usize, gap: f64) -> impl Iterator<Item = Self> {
        let w = (self.w - gap * (count.max(1) - 1) as f64) / count.max(1) as f64;
        (0..count).map(move |i| Self { x: self.x + i as f64 * (w + gap), w, ..self })
    }
}

/// Forgets measured text and loaded symbols, for example when a window closes.
pub fn clear_caches() {
    text::clear();
    painter::clear_symbols();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colors_and_rects() {
        assert_eq!(Color::parse("#10B981"), Some(Color(0x10B9_81FF)));
        assert_eq!(Color::parse("10B981"), None);
        assert_eq!(Color::rgb(0).mix(Color::rgb(0xFFFFFF), 0.5), Color::rgb(0x808080));
        assert!((Color::rgb(0).contrast(Color::rgb(0xFFFFFF)) - 21.0).abs() < 0.01);
        let mut r = Rect::new(0.0, 0.0, 100.0, 50.0);
        assert_eq!(r.take_left(10.0), Rect::new(0.0, 0.0, 10.0, 50.0));
        assert_eq!(r.take_right(10.0), Rect::new(90.0, 0.0, 10.0, 50.0));
        assert_eq!(r.columns(2, 10.0).nth(1), Some(Rect::new(55.0, 0.0, 35.0, 50.0)));
    }
}
