//! Draws annotations, the same way on the screen and in the finished picture.
use minimalad_image_editor::{
    editor::{Kind, Mark, Redaction},
    redact::{self, Small},
};
use minimalad_platform_macos::picture::Picture;
use minimalad_ui::{Bitmap, Color, Font, Painter, Rect, Weight};
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::CGImage;
use std::cell::RefCell;

/// Mosaic and blur for one strength, with the area they cover in points.
type Blocks = (CFRetained<CGImage>, CFRetained<CGImage>, Rect);

/// The frozen picture of a display.
pub struct Backdrop {
    pub picture: Picture,
    pub image: CFRetained<CGImage>,
    /// Size in points.
    pub size: (f64, f64),
    pub scale: f64,
    /// Made when first needed.
    blocks: RefCell<[Option<Blocks>; 3]>,
}

impl Backdrop {
    pub fn new(picture: Picture, scale: f64) -> Self {
        let size = (picture.width as f64 / scale, picture.height as f64 / scale);
        Self { image: picture.image(), picture, size, scale, blocks: RefCell::default() }
    }

    fn with_blocks(&self, strength: u8, use_blocks: impl FnOnce(&Blocks)) {
        let mut all = self.blocks.borrow_mut();
        use_blocks(all[usize::from(strength.min(2))].get_or_insert_with(|| {
            let p = &self.picture;
            let block = redact::block_size(strength, self.scale);
            let small = redact::mosaic(p.pixels(), p.width, p.height, p.stride, block);
            let soft = redact::soften(&small);
            let side = block as f64 / self.scale;
            let area = Rect::new(0.0, 0.0, small.width as f64 * side, small.height as f64 * side);
            let image = |s: Small| Picture::new(s.width, s.height, s.pixels).image();
            (image(small), image(soft), area)
        }));
    }

    pub fn pixel_at(&self, x: f64, y: f64) -> (usize, usize) {
        let to = |v: f64, max: usize| ((v * self.scale).floor().max(0.0) as usize).min(max - 1);
        (to(x, self.picture.width), to(y, self.picture.height))
    }

    pub fn draw_mark(&self, p: &Painter, m: &Mark) {
        let color = Color::rgb(m.color);
        let (x, y, w, h) = m.bounds();
        let bounds = Rect::new(x, y, w, h);
        let line = || m.points.iter().copied().chain((m.points.len() == 1).then_some((x + 0.01, y)));
        match &m.kind {
            Kind::Rectangle => p.border(bounds.inset(-m.width / 2.0, -m.width / 2.0), 1.0, m.width, color),
            Kind::Ellipse => p.ellipse(bounds, color, Some(m.width)),
            Kind::Line | Kind::Pencil => p.polyline(line(), m.width, color),
            Kind::Marker => p.polyline(line(), m.width, color.alpha(0.4)),
            Kind::Arrow => {
                let (shaft, head) = m.arrow();
                p.polyline(shaft, m.width, color);
                if let Some(head) = head {
                    p.polygon(head, color);
                }
            }
            Kind::Eraser => p.in_stroke(line(), m.width, || {
                p.image(&self.image, Rect::new(0.0, 0.0, self.size.0, self.size.1));
            }),
            Kind::Text(text) => {
                let font = Font::new(m.width, Weight::Regular);
                let height = m.width * 1.2;
                for (i, line) in text.lines().enumerate() {
                    p.text(line, Rect::new(x, y + i as f64 * height, 1e5, height), font, color, 0.0);
                }
            }
            Kind::Redact { mode: Redaction::Brush, strength } => self.with_blocks(*strength, |(mosaic, _, area)| {
                p.in_stroke(line(), m.width, || {
                    p.smooth(false);
                    p.image(mosaic, *area);
                });
            }),
            Kind::Redact { mode, strength } => {
                if w < 1.0 || h < 1.0 {
                    return;
                }
                // Outward to whole points, so that no soft edge lets covered pixels shine through.
                let (l, t) = (x.floor(), y.floor());
                let r = Rect::new(l, t, (x + w).ceil() - l, (y + h).ceil() - t);
                match mode {
                    Redaction::Blackout => p.rect(r, Color::rgb(0)),
                    Redaction::SolidRectangle => p.rect(r, color),
                    Redaction::SolidEllipse => p.ellipse(r, color, None),
                    _ => self.with_blocks(*strength, |(mosaic, soft, area)| {
                        let draw = || {
                            p.smooth(*mode == Redaction::Blur);
                            p.image(if *mode == Redaction::Blur { soft } else { mosaic }, *area);
                        };
                        if mode.is_ellipse() {
                            p.in_ellipse(r, draw);
                        } else {
                            p.clipped(r, 0.0, draw);
                        }
                    }),
                }
            }
        }
    }

    /// The finished picture of `area`, at full resolution.
    pub fn render(&self, area: Rect, marks: &[Mark]) -> Picture {
        let b = Bitmap::draw(area.w, area.h, self.scale, |p| {
            p.moved(-area.x, -area.y, || {
                p.smooth(false);
                p.image(&self.image, Rect::new(0.0, 0.0, self.size.0, self.size.1));
                p.smooth(true);
                marks.iter().for_each(|m| self.draw_mark(p, m));
            });
        });
        Picture::new(b.width, b.height, b.pixels)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn backdrop() -> Backdrop {
        // Fine stripes, so that every kind of covering changes the pixels.
        let pixels = (0..200 * 100).map(|i| if i % 2 == 0 { 0xFFFF_FFFF } else { 0xFF20_4060 }).collect();
        Backdrop::new(Picture::new(200, 100, pixels), 2.0)
    }

    fn mark(kind: Kind) -> Mark {
        Mark { kind, points: vec![(10.0, 10.0), (40.0, 30.0)], width: 4.0, color: 0xFF0000 }
    }

    #[test]
    fn without_marks_the_pixels_are_untouched() {
        let b = backdrop();
        let out = b.render(Rect::new(5.0, 5.0, 50.0, 40.0), &[]);
        assert_eq!((out.width, out.height), (100, 80));
        for y in 0..80 {
            assert_eq!(out.row(y), &b.picture.row(y + 10)[10..110]);
        }
    }

    #[test]
    fn redaction_leaves_nothing_of_the_original() {
        let b = backdrop();
        let all = Rect::new(0.0, 0.0, 100.0, 50.0);
        for mode in [Redaction::Rectangle, Redaction::Blackout, Redaction::Blur, Redaction::SolidRectangle] {
            let out = b.render(all, &[mark(Kind::Redact { mode, strength: 1 })]);
            for y in 20..60 {
                let same = out.row(y)[20..80].iter().zip(&b.picture.row(y)[20..80]).filter(|(a, b)| a == b).count();
                assert_eq!(same, 0, "{mode:?} row {y}");
            }
            assert_eq!(out.row(10), b.picture.row(10), "{mode:?} outside");
        }
    }

    #[test]
    fn every_mark_draws_and_the_eraser_removes() {
        let b = backdrop();
        let all = Rect::new(0.0, 0.0, 100.0, 50.0);
        let changed = |marks: &[Mark]| {
            let out = b.render(all, marks);
            (0..100).map(|y| out.row(y).iter().zip(b.picture.row(y)).filter(|(a, b)| a != b).count()).sum::<usize>()
        };
        let text = Kind::Text("Ag 中".into());
        for kind in [Kind::Rectangle, Kind::Ellipse, Kind::Line, Kind::Arrow, Kind::Pencil, Kind::Marker, text] {
            assert!(changed(&[mark(kind.clone())]) > 50, "{kind:?}");
        }
        let eraser = Mark { width: 60.0, ..mark(Kind::Eraser) };
        let left = changed(&[mark(Kind::Line), eraser]);
        assert!(left < 20, "{left}");
    }
}
