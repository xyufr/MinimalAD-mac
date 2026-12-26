use minimalad_core::geometry::{Edges, PixelRect};

pub const FRAME_RATE: i32 = 30;
/// Smallest width and height that the H.264 encoder accepts.
pub const MIN_SIZE: i32 = 64;
// Largest picture of H.264 level 5.2, which encoders and common players support.
const MAX_SIDE: f64 = 4096.0;
const MAX_PIXELS: f64 = 4096.0 * 2304.0;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct VideoFormat {
    pub width: i32,
    pub height: i32,
    pub bit_rate: i32,
}

impl VideoFormat {
    /// Keeps the size of the area when possible, because scaling blurs text. H.264 needs even sizes, so an odd row
    /// or column is trimmed; larger areas are scaled down. `None` when the area is too small.
    pub fn for_area(width: i32, height: i32) -> Option<Self> {
        if width.min(height) < MIN_SIZE {
            return None;
        }
        let (w, h) = (f64::from(width), f64::from(height));
        let scale = (MAX_SIDE / w.max(h)).min((MAX_PIXELS / (w * h)).sqrt()).min(1.0);
        let even = |side: f64| ((side * scale) as i32 & !1).max(MIN_SIZE);
        let (width, height) = (even(w), even(h));
        let rate = f64::from(width) * f64::from(height) * f64::from(FRAME_RATE) * 0.1;
        Some(Self { width, height, bit_rate: rate.clamp(1e6, 30e6) as i32 })
    }
}

/// Drags edges of the area. They stop at `bounds` and where the area would become too small to record.
pub fn resize_area(start: PixelRect, edges: Edges, dx: i32, dy: i32, bounds: PixelRect) -> PixelRect {
    let (mut left, mut top, mut right, mut bottom) = (start.x, start.y, start.right(), start.bottom());
    if edges.has(Edges::LEFT) {
        left = (left + dx).min(right - MIN_SIZE).max(bounds.x);
    }
    if edges.has(Edges::RIGHT) {
        right = (right + dx).max(left + MIN_SIZE).min(bounds.right());
    }
    if edges.has(Edges::TOP) {
        top = (top + dy).min(bottom - MIN_SIZE).max(bounds.y);
    }
    if edges.has(Edges::BOTTOM) {
        bottom = (bottom + dy).max(top + MIN_SIZE).min(bounds.bottom());
    }
    PixelRect::new(left, top, right - left, bottom - top)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_and_rates() {
        let size = |w, h| VideoFormat::for_area(w, h).map(|f| (f.width, f.height));
        assert_eq!(size(1920, 1080), Some((1920, 1080)));
        assert_eq!(size(3840, 2160), Some((3840, 2160)));
        assert_eq!(size(801, 603), Some((800, 602)));
        assert_eq!(size(64, 65), Some((64, 64)));
        assert_eq!((size(63, 500), size(500, 63)), (None, None));
        for (w, h) in [(7680, 2160), (5120, 2880), (2160, 7680)] {
            let f = VideoFormat::for_area(w, h).unwrap();
            assert!(f.width.max(f.height) <= 4096 && f.width * f.height <= 4096 * 2304);
            assert_eq!(f.width % 2 + f.height % 2, 0);
            let (a, b) = (f64::from(w) / f64::from(h), f64::from(f.width) / f64::from(f.height));
            assert!((a - b).abs() < 0.01);
        }
        let rate = |w, h| VideoFormat::for_area(w, h).unwrap().bit_rate;
        assert_eq!(rate(64, 64), 1_000_000);
        assert!((5_000_000..8_000_000).contains(&rate(1920, 1080)));
        assert!((20_000_000..=30_000_000).contains(&rate(4096, 2304)));
    }

    #[test]
    fn area_stays_in_bounds_and_large_enough() {
        let start = PixelRect::new(100, 200, 300, 200);
        let bounds = PixelRect::new(-500, 0, 2500, 1000);
        let (lt, rb) = (Edges::LEFT | Edges::TOP, Edges::RIGHT | Edges::BOTTOM);
        for (edges, dx, dy, x, y, w, h) in [
            (lt, -30, 20, 70, 220, 330, 180),
            (Edges::RIGHT, 50, 999, 100, 200, 350, 200),
            (lt, -900, -900, -500, 0, 900, 400),
            (rb, 9000, 9000, 100, 200, 1900, 800),
            (lt, 900, 900, 336, 336, 64, 64),
            (rb, -900, -900, 100, 200, 64, 64),
        ] {
            assert_eq!(resize_area(start, edges, dx, dy, bounds), PixelRect::new(x, y, w, h));
        }
    }
}
