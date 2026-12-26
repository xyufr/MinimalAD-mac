use crate::{text, Color, Font, Rect, Weight};
use objc2::rc::Retained;
use objc2_app_kit::{NSColor, NSCompositingOperation, NSImage, NSImageSymbolConfiguration};
use objc2_core_foundation::{CFRetained, CGAffineTransform, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{CGContext, CGImage, CGInterpolationQuality, CGLineCap, CGLineJoin, CGPath};
use objc2_foundation::{NSArray, NSString};
use std::{cell::RefCell, collections::HashMap};

type SymbolKey = (&'static str, u16, Weight, Color);

thread_local! {
    static SYMBOLS: RefCell<HashMap<SymbolKey, Option<Retained<NSImage>>>> = RefCell::default();
}

impl From<Rect> for CGRect {
    fn from(r: Rect) -> Self {
        CGRect { origin: CGPoint { x: r.x, y: r.y }, size: CGSize { width: r.w, height: r.h } }
    }
}

impl From<CGRect> for Rect {
    fn from(r: CGRect) -> Self {
        Rect::new(r.origin.x, r.origin.y, r.size.width, r.size.height)
    }
}

/// Draws on a context whose y axis points down. Must also be AppKit's current context for symbols to appear.
pub(crate) fn clear_symbols() {
    SYMBOLS.take();
}

pub struct Painter<'a> {
    pub(crate) ctx: &'a CGContext,
}

impl<'a> Painter<'a> {
    pub fn new(ctx: &'a CGContext) -> Self {
        CGContext::set_text_matrix(Some(ctx), CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: -1.0, tx: 0.0, ty: 0.0 });
        Self { ctx }
    }

    pub fn context(&self) -> &CGContext {
        self.ctx
    }

    fn fill_color(&self, c: Color) {
        let [r, g, b, a] = c.parts();
        CGContext::set_rgb_fill_color(Some(self.ctx), r, g, b, a);
    }

    fn stroke_color(&self, c: Color, width: f64) {
        let [r, g, b, a] = c.parts();
        CGContext::set_rgb_stroke_color(Some(self.ctx), r, g, b, a);
        CGContext::set_line_width(Some(self.ctx), width);
    }

    fn rounded(&self, r: Rect, radius: f64) {
        let radius = radius.min(r.w / 2.0).min(r.h / 2.0).max(0.0);
        // SAFETY: a null transform means none, and the radius is at most half of each side.
        let path: CFRetained<CGPath> = unsafe { CGPath::with_rounded_rect(r.into(), radius, radius, std::ptr::null()) };
        CGContext::add_path(Some(self.ctx), Some(&path));
    }

    pub fn rect(&self, r: Rect, color: Color) {
        self.fill_color(color);
        CGContext::fill_rect(Some(self.ctx), r.into());
    }

    pub fn fill(&self, r: Rect, radius: f64, color: Color) {
        if r.w <= 0.0 || r.h <= 0.0 || color.0 & 0xFF == 0 {
            return;
        }
        self.fill_color(color);
        self.rounded(r, radius);
        CGContext::fill_path(Some(self.ctx));
    }

    /// A line of `width` just inside the edge of `r`.
    pub fn border(&self, r: Rect, radius: f64, width: f64, color: Color) {
        self.stroke_color(color, width);
        self.rounded(r.inset(width / 2.0, width / 2.0), radius - width / 2.0);
        CGContext::stroke_path(Some(self.ctx));
    }

    pub fn polyline(&self, points: impl IntoIterator<Item = (f64, f64)>, width: f64, color: Color) {
        self.stroke_color(color, width);
        CGContext::set_line_join(Some(self.ctx), CGLineJoin::Round);
        CGContext::set_line_cap(Some(self.ctx), CGLineCap::Round);
        self.trace(points);
        CGContext::stroke_path(Some(self.ctx));
    }

    pub fn polygon(&self, points: impl IntoIterator<Item = (f64, f64)>, color: Color) {
        self.fill_color(color);
        self.trace(points);
        CGContext::fill_path(Some(self.ctx));
    }

    fn trace(&self, points: impl IntoIterator<Item = (f64, f64)>) {
        for (i, (x, y)) in points.into_iter().enumerate() {
            if i == 0 {
                CGContext::move_to_point(Some(self.ctx), x, y);
            } else {
                CGContext::add_line_to_point(Some(self.ctx), x, y);
            }
        }
    }

    /// Runs `draw` with everything outside of the rounded rectangle hidden.
    pub fn clipped(&self, r: Rect, radius: f64, draw: impl FnOnce()) {
        CGContext::save_g_state(Some(self.ctx));
        self.rounded(r, radius);
        CGContext::clip(Some(self.ctx));
        draw();
        CGContext::restore_g_state(Some(self.ctx));
    }

    pub fn text_width(&self, text: &str, font: Font) -> f64 {
        text::line(font, text, f64::INFINITY).width
    }

    /// Draws one line, vertically centered in `r`, cut with an ellipsis if needed. `align` is 0 for left, 0.5 for
    /// center and 1 for right. Returns the width.
    pub fn text(&self, text: &str, r: Rect, font: Font, color: Color, align: f64) -> f64 {
        if text.is_empty() || r.w <= 0.0 {
            return 0.0;
        }
        let line = text::line(font, text, r.w);
        let x = r.x + (r.w - line.width) * align;
        let y = r.y + (r.h + line.ascent - line.descent) / 2.0;
        self.fill_color(color);
        CGContext::set_text_position(Some(self.ctx), x, y);
        // SAFETY: line and context are valid objects.
        unsafe { line.line.draw(self.ctx) };
        line.width
    }

    /// Breaks text into lines that fit `width`: between words, and between any two characters of Chinese text.
    pub fn wrap<'t>(&self, text: &'t str, width: f64, font: Font) -> Vec<&'t str> {
        let mut lines = Vec::new();
        for paragraph in text.split('\n') {
            let (mut start, mut fits) = (0, 0);
            let mut previous = ' ';
            for (i, c) in paragraph.char_indices() {
                let break_here = previous == ' ' || c > '\u{2E7F}' && !"，。！？、；：）".contains(c);
                if break_here && i > start {
                    if self.text_width(paragraph[start..i].trim_end(), font) > width && fits > start {
                        lines.push(paragraph[start..fits].trim_end());
                        start = fits;
                    }
                    fits = i;
                }
                previous = c;
            }
            if self.text_width(&paragraph[start..], font) > width && fits > start {
                lines.push(paragraph[start..fits].trim_end());
                start = fits;
            }
            lines.push(&paragraph[start..]);
        }
        lines
    }

    /// Draws an SF Symbol centered in `r`.
    pub fn symbol(&self, name: &'static str, r: Rect, size: f64, weight: Weight, color: Color) {
        SYMBOLS.with_borrow_mut(|cache| {
            if cache.len() > 300 {
                cache.clear();
            }
            let key = (name, (size * 10.0) as u16, weight, color);
            let Some(image) = cache.entry(key).or_insert_with(|| load_symbol(name, size, weight, color)) else {
                return;
            };
            let s = image.size();
            let at = Rect::new(r.x + (r.w - s.width) / 2.0, r.y + (r.h - s.height) / 2.0, s.width, s.height);
            // SAFETY: a zero source rectangle means the whole image; hints are optional.
            unsafe {
                image.drawInRect_fromRect_operation_fraction_respectFlipped_hints(
                    at.into(),
                    Rect::default().into(),
                    NSCompositingOperation::SourceOver,
                    1.0,
                    true,
                    None,
                );
            }
        });
    }

    /// Fills or outlines an ellipse.
    pub fn ellipse(&self, r: Rect, color: Color, line: Option<f64>) {
        match line {
            Some(width) => {
                self.stroke_color(color, width);
                CGContext::stroke_ellipse_in_rect(Some(self.ctx), r.into());
            }
            None => {
                self.fill_color(color);
                CGContext::fill_ellipse_in_rect(Some(self.ctx), r.into());
            }
        }
    }

    /// Everything in `outer` except `hole`.
    pub fn around(&self, outer: Rect, hole: Rect, color: Color) {
        self.fill_color(color);
        CGContext::add_rect(Some(self.ctx), outer.into());
        CGContext::add_rect(Some(self.ctx), hole.into());
        CGContext::eo_fill_path(Some(self.ctx));
    }

    /// Runs `draw` clipped to an ellipse.
    pub fn in_ellipse(&self, r: Rect, draw: impl FnOnce()) {
        CGContext::save_g_state(Some(self.ctx));
        CGContext::add_ellipse_in_rect(Some(self.ctx), r.into());
        CGContext::clip(Some(self.ctx));
        draw();
        CGContext::restore_g_state(Some(self.ctx));
    }

    /// Runs `draw` clipped to a round brush stroke.
    pub fn in_stroke(&self, points: impl IntoIterator<Item = (f64, f64)>, width: f64, draw: impl FnOnce()) {
        CGContext::save_g_state(Some(self.ctx));
        CGContext::set_line_width(Some(self.ctx), width);
        CGContext::set_line_join(Some(self.ctx), CGLineJoin::Round);
        CGContext::set_line_cap(Some(self.ctx), CGLineCap::Round);
        self.trace(points);
        CGContext::replace_path_with_stroked_path(Some(self.ctx));
        CGContext::clip(Some(self.ctx));
        draw();
        CGContext::restore_g_state(Some(self.ctx));
    }

    /// Chooses between sharp and smooth enlarging for the next images.
    pub fn smooth(&self, on: bool) {
        let quality = if on { CGInterpolationQuality::High } else { CGInterpolationQuality::None };
        CGContext::set_interpolation_quality(Some(self.ctx), quality);
    }

    /// Moves the origin for `draw`.
    pub fn moved(&self, dx: f64, dy: f64, draw: impl FnOnce()) {
        CGContext::save_g_state(Some(self.ctx));
        CGContext::translate_ctm(Some(self.ctx), dx, dy);
        draw();
        CGContext::restore_g_state(Some(self.ctx));
    }

    /// Makes `r` fully transparent.
    pub fn clear(&self, r: Rect) {
        CGContext::clear_rect(Some(self.ctx), r.into());
    }

    /// Draws an image upright although the y axis points down.
    pub fn image(&self, image: &CGImage, r: Rect) {
        CGContext::save_g_state(Some(self.ctx));
        CGContext::translate_ctm(Some(self.ctx), r.x, r.bottom());
        CGContext::scale_ctm(Some(self.ctx), 1.0, -1.0);
        CGContext::draw_image(Some(self.ctx), Rect::new(0.0, 0.0, r.w, r.h).into(), Some(image));
        CGContext::restore_g_state(Some(self.ctx));
    }
}

fn load_symbol(name: &str, size: f64, weight: Weight, color: Color) -> Option<Retained<NSImage>> {
    let image = NSImage::imageWithSystemSymbolName_accessibilityDescription(&NSString::from_str(name), None)?;
    let [r, g, b, a] = color.parts();
    let color = NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, a);
    let shape = NSImageSymbolConfiguration::configurationWithPointSize_weight(size, Font::ns_weight(weight));
    let tint = NSImageSymbolConfiguration::configurationWithPaletteColors(&NSArray::from_retained_slice(&[color]));
    image.imageWithSymbolConfiguration(&shape.configurationByApplyingConfiguration(&tint))
}
