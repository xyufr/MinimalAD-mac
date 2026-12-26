//! Design tokens: colors for each theme, and the type, spacing and radius scales that all pages share.
use minimalad_config::Theme;
use minimalad_renderer::{Color, Font, Weight};

pub mod space {
    pub const XS: f64 = 4.0;
    pub const S: f64 = 8.0;
    pub const M: f64 = 12.0;
    pub const L: f64 = 16.0;
    pub const XL: f64 = 24.0;
}

pub mod radius {
    pub const CONTROL: f64 = 6.0;
    pub const CARD: f64 = 10.0;
    pub const PANEL: f64 = 12.0;
}

pub fn title() -> Font {
    Font::new(17.0, Weight::Bold)
}
pub fn heading() -> Font {
    Font::new(13.0, Weight::Semibold)
}
pub fn body() -> Font {
    Font::new(12.5, Weight::Regular)
}
pub fn strong() -> Font {
    Font::new(12.5, Weight::Medium)
}
pub fn caption() -> Font {
    Font::new(11.0, Weight::Regular)
}
pub fn number() -> Font {
    Font::new(12.0, Weight::Medium).digits()
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Tokens {
    pub window: Color,
    pub sidebar: Color,
    pub card: Color,
    pub border: Color,
    pub text: Color,
    pub text2: Color,
    pub text3: Color,
    pub accent: Color,
    pub accent_text: Color,
    pub on_accent: Color,
    pub control: Color,
    pub control_text: Color,
    pub selected: Color,
    pub selected_text: Color,
    pub input: Color,
    pub input_border: Color,
    pub track: Color,
    pub ok: (Color, Color),
    pub warn: (Color, Color),
    pub info: (Color, Color),
    pub neutral: (Color, Color),
    pub danger: Color,
    pub dark: bool,
}

const fn c(hex: u32) -> Color {
    Color::rgb(hex)
}

pub const LIGHT: Tokens = Tokens {
    window: c(0xF3F6FA),
    sidebar: c(0xE9EEF5),
    card: c(0xFFFFFF),
    border: c(0xE2E8F0),
    text: c(0x0F172A),
    text2: c(0x475569),
    text3: c(0x64748B),
    accent: c(0x255ADA),
    accent_text: c(0x255ADA),
    on_accent: c(0xFFFFFF),
    control: c(0xEAF0FA),
    control_text: c(0x254578),
    selected: c(0xDCE8FF),
    selected_text: c(0x174FC3),
    input: c(0xFFFFFF),
    input_border: c(0xC6D3E5),
    track: c(0xE2E8F0),
    ok: (c(0xD1FAE5), c(0x065F46)),
    warn: (c(0xFEF3C7), c(0x92400E)),
    info: (c(0xE0F2FE), c(0x0369A1)),
    neutral: (c(0xE2E8F0), c(0x475569)),
    danger: c(0xC81E1E),
    dark: false,
};

pub const SUNNY: Tokens = Tokens {
    window: c(0xF5EAC8),
    sidebar: c(0xEEDFB5),
    card: c(0xFDF5E2),
    border: c(0xE6D5A0),
    text: c(0x2B2109),
    text2: c(0x6B5930),
    text3: c(0x7A6638),
    accent: c(0x8B6719),
    accent_text: c(0x7A5810),
    on_accent: c(0xFFFDF6),
    control: c(0xEFDFB0),
    control_text: c(0x5A430E),
    selected: c(0xE6D08C),
    selected_text: c(0x5A430E),
    input: c(0xFFFBF1),
    input_border: c(0xE0CB8E),
    track: c(0xE6D5A0),
    ok: (c(0xDDE8B8), c(0x3D5412)),
    warn: (c(0xFBE3A8), c(0x8A3D0A)),
    info: (c(0xDCE8E0), c(0x1F5A63)),
    neutral: (c(0xEADBB0), c(0x6B5930)),
    danger: c(0xA3260F),
    dark: false,
};

pub const DARK: Tokens = Tokens {
    window: c(0x14171D),
    sidebar: c(0x1A1E26),
    card: c(0x1E232C),
    border: c(0x2E3542),
    text: c(0xE8EDF5),
    text2: c(0xA9B5C7),
    text3: c(0x8A96A9),
    accent: c(0x3B6FE0),
    accent_text: c(0x8AB0FF),
    on_accent: c(0xFFFFFF),
    control: c(0x2A3240),
    control_text: c(0xC9D8F0),
    selected: c(0x26375C),
    selected_text: c(0xA9C5FF),
    input: c(0x171B23),
    input_border: c(0x3B4556),
    track: c(0x303846),
    ok: (c(0x10392E), c(0x7FE3BF)),
    warn: (c(0x45330F), c(0xFCD97A)),
    info: (c(0x12344A), c(0x8BD0F7)),
    neutral: (c(0x303846), c(0xB4C2D6)),
    danger: c(0xFF8A80),
    dark: true,
};

pub fn tokens(theme: Theme) -> &'static Tokens {
    match theme {
        Theme::Light => &LIGHT,
        Theme::Sunny => &SUNNY,
        Theme::Dark => &DARK,
    }
}

impl Tokens {
    /// User-chosen signal colors are made for dark bars; on a light background they are darkened to stay readable.
    pub fn signal(&self, hex: &str) -> Color {
        let color = Color::parse(hex).unwrap_or(c(0x10B981));
        let mut out = color;
        while !self.dark && out.contrast(self.card) < 3.2 {
            out = out.mix(c(0x000000), 0.08);
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// WCAG AA for normal text in every theme.
    #[test]
    fn text_is_readable() {
        for t in [LIGHT, SUNNY, DARK] {
            for (text, back) in [
                (t.text, t.window),
                (t.text, t.card),
                (t.text2, t.window),
                (t.text2, t.card),
                (t.text2, t.sidebar),
                (t.text3, t.card),
                (t.accent_text, t.card),
                (t.on_accent, t.accent),
                (t.control_text, t.control),
                (t.selected_text, t.selected),
                (t.danger, t.card),
                (t.ok.1, t.ok.0),
                (t.warn.1, t.warn.0),
                (t.info.1, t.info.0),
                (t.neutral.1, t.neutral.0),
            ] {
                assert!(text.contrast(back) >= 4.5, "{text:x?} on {back:x?}: {:.2}", text.contrast(back));
            }
            for hex in minimalad_config::DEFAULT_COLORS {
                assert!(t.signal(hex).contrast(t.card) >= 3.0, "{hex}");
            }
        }
    }
}
