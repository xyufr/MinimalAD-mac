use crate::Painter;
use objc2_app_kit::NSGraphicsContext;
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::{
    kCGColorSpaceSRGB, CGBitmapContextCreate, CGColorSpace, CGContext, CGImageAlphaInfo, CGImageByteOrderInfo,
};

/// A picture in memory: 32-bit BGRA with premultiplied alpha, rows from top to bottom without padding.
pub struct Bitmap {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u32>,
}

impl Bitmap {
    /// Draws `width` by `height` points at `scale` pixels per point.
    pub fn draw(width: f64, height: f64, scale: f64, draw: impl FnOnce(&Painter)) -> Self {
        let (w, h) = ((width * scale).ceil() as usize, (height * scale).ceil() as usize);
        let mut pixels = vec![0u32; w * h];
        let info = CGImageAlphaInfo::PremultipliedFirst.0 | CGImageByteOrderInfo::Order32Little.0;
        // SAFETY: the context writes only to `pixels`, which has exactly the given size and outlives it.
        let ctx: CFRetained<CGContext> = unsafe {
            let space = CGColorSpace::with_name(Some(kCGColorSpaceSRGB));
            CGBitmapContextCreate(pixels.as_mut_ptr().cast(), w, h, 8, w * 4, space.as_deref(), info)
                .expect("a supported pixel format")
        };
        CGContext::translate_ctm(Some(&ctx), 0.0, h as f64);
        CGContext::scale_ctm(Some(&ctx), scale, -scale);
        NSGraphicsContext::saveGraphicsState_class();
        let current = NSGraphicsContext::graphicsContextWithCGContext_flipped(&ctx, true);
        NSGraphicsContext::setCurrentContext(Some(&current));
        draw(&Painter::new(&ctx));
        NSGraphicsContext::restoreGraphicsState_class();
        drop((current, ctx));
        Self { width: w, height: h, pixels }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Color, Font, Rect, Weight};

    #[test]
    fn draws_shapes_text_and_symbols_upright() {
        let red = Color::rgb(0xFF0000);
        let b = Bitmap::draw(40.0, 20.0, 2.0, |p| p.rect(Rect::new(0.0, 0.0, 40.0, 5.0), red));
        assert_eq!((b.width, b.height), (80, 40));
        assert_eq!((b.pixels[0], b.pixels[39 * 80]), (0xFFFF_0000, 0));

        // "L" has its foot at the bottom, and "T" its bar at the top.
        let ink = |text: &str| {
            let b = Bitmap::draw(40.0, 40.0, 1.0, |p| {
                p.text(text, Rect::new(0.0, 0.0, 40.0, 40.0), Font::new(30.0, Weight::Bold), red, 0.5);
            });
            let rows = |r: std::ops::Range<usize>| r.flat_map(|y| b.pixels[y * 40..(y + 1) * 40].to_vec());
            let count = |r| rows(r).filter(|p| p >> 24 > 128).count();
            (count(0..20), count(20..40))
        };
        assert!(ink("L").0 < ink("L").1 && ink("T").0 > ink("T").1);

        let s = Bitmap::draw(20.0, 20.0, 2.0, |p| {
            p.symbol("gearshape", Rect::new(0.0, 0.0, 20.0, 20.0), 14.0, Weight::Medium, red);
        });
        assert!(s.pixels.iter().filter(|p| **p >> 24 > 128).count() > 100);
        assert!(s.pixels.iter().all(|p| p & 0xFFFF == 0), "only red");
    }

    #[test]
    fn cuts_and_wraps_text() {
        Bitmap::draw(1.0, 1.0, 1.0, |p| {
            let font = Font::new(12.0, Weight::Regular);
            let long = "The quick brown fox jumps over the lazy dog";
            assert!(p.text(long, Rect::new(0.0, 0.0, 60.0, 20.0), font, Color::rgb(0), 0.0) <= 60.0);
            let lines = p.wrap(long, 100.0, font);
            assert!(lines.len() >= 3 && lines.iter().all(|l| p.text_width(l, font) <= 100.0));
            assert_eq!(lines.join(" "), long);
            let zh = "查找系统与应用不再需要的临时文件、缓存与旧日志。";
            let lines = p.wrap(zh, 80.0, font);
            assert!(lines.len() > 2 && lines.concat() == zh, "{lines:?}");
        });
    }
}
