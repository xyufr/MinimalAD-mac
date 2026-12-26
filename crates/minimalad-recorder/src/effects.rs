//! Makes the mouse easy to follow in a video. Works on 32-bit BGRA pixels (`0xAARRGGBB`) in place.
use minimalad_config::MouseEffect;

pub const RING_TIME: f64 = 0.5;
/// From the click until the lens starts to shrink.
pub const LENS_TIME: f64 = 1.2;
pub const LENS_GROW_TIME: f64 = 0.25;
pub const LEFT_COLOR: u32 = 0xF5222D;
pub const RIGHT_COLOR: u32 = 0x1A82FF;
const HALO_COLOR: u32 = 0xFFD600;
const HALO_RADIUS: f64 = 24.0;
const RING_START: f64 = 12.0;
const RING_END: f64 = 42.0;
const RING_WIDTH: f64 = 4.0;
const LENS_RADIUS: f64 = 130.0;
const LENS_ZOOM: f64 = 1.8;
// Large enough for a double click with a shaky hand, but gone when the pointer reaches the next target.
const LENS_LEAVE: f64 = 60.0;

type Point = (i32, i32);

pub struct PointerEffects {
    scale: f64,
    effect: MouseEffect,
    click: Option<(Point, f64)>,
    center: Point,
    /// From 0 (no lens) to 1 (full size).
    lens: f64,
    last_draw: f64,
    source: Vec<u32>,
    rings: Vec<(Point, u32, f64)>,
}

struct Canvas<'a> {
    pixels: &'a mut [u32],
    w: i32,
    h: i32,
    stride: usize,
}

impl PointerEffects {
    pub fn new(scale: f64, effect: MouseEffect) -> Self {
        Self {
            scale: scale.max(0.5),
            effect,
            click: None,
            center: (0, 0),
            lens: 0.0,
            last_draw: 0.0,
            source: Vec::new(),
            rings: Vec::new(),
        }
    }

    pub fn effect(&self) -> MouseEffect {
        self.effect
    }

    pub fn set_effect(&mut self, effect: MouseEffect) {
        if effect != self.effect {
            self.effect = effect;
            self.rings.clear();
            self.click = None;
            self.lens = 0.0;
        }
    }

    /// Whether the picture changes although neither the screen nor the pointer does.
    pub fn is_animating(&self) -> bool {
        !self.rings.is_empty() || self.click.is_some() || self.lens > 0.0
    }

    /// Whether anything is drawn on the frame.
    pub fn is_visible(&self, pointer: Option<Point>) -> bool {
        self.is_animating() || (self.effect == MouseEffect::Colors && pointer.is_some())
    }

    pub fn click(&mut self, at: Point, right: bool, now: f64) {
        match self.effect {
            MouseEffect::Colors => self.rings.push((at, if right { RIGHT_COLOR } else { LEFT_COLOR }, now)),
            MouseEffect::Lens => {
                self.click = Some((at, now));
                self.center = at;
            }
            MouseEffect::None => {}
        }
    }

    /// Draws into a `w` by `h` picture with `stride` pixels per row. `pointer` is `None` while the pointer is
    /// hidden; `held` is the color of the button being held down; `now` is the recording time in seconds.
    pub fn draw(
        &mut self,
        pixels: &mut [u32],
        (w, h, stride): (usize, usize, usize),
        pointer: Option<Point>,
        held: Option<u32>,
        now: f64,
    ) {
        if w == 0 || h == 0 || stride < w || pixels.len() < (h - 1) * stride + w {
            return;
        }
        let mut canvas = Canvas { pixels, w: w as i32, h: h as i32, stride };
        match self.effect {
            MouseEffect::Lens => {
                self.update_lens(pointer, now);
                self.draw_lens(&mut canvas);
            }
            MouseEffect::Colors => {
                if let Some(p) = pointer {
                    let opacity = if held.is_some() { 0.45 } else { 0.35 };
                    canvas.ring(p, 0.0, HALO_RADIUS * self.scale, held.unwrap_or(HALO_COLOR), opacity);
                }
                self.rings.retain(|r| now - r.2 < RING_TIME);
                for &(center, color, start) in &self.rings {
                    let part = ((now - start) / RING_TIME).max(0.0);
                    // Fast at first, then slowing down.
                    let ease = 1.0 - (1.0 - part).powi(2);
                    let radius = (RING_START + (RING_END - RING_START) * ease) * self.scale;
                    canvas.ring(center, radius - RING_WIDTH * self.scale, radius, color, 1.0 - part * part);
                }
            }
            MouseEffect::None => {}
        }
    }

    fn update_lens(&mut self, pointer: Option<Point>, now: f64) {
        // The place under the pointer does not shift, so the pointer always shows what it points at.
        self.center = pointer.unwrap_or(self.center);
        if let Some(((x, y), time)) = self.click {
            let distance = f64::from(self.center.0 - x).hypot(f64::from(self.center.1 - y));
            if now - time >= LENS_TIME || distance > LENS_LEAVE * self.scale {
                self.click = None;
            }
        }
        let change = ((now - self.last_draw) / LENS_GROW_TIME).max(0.0);
        self.lens = (self.lens + if self.click.is_some() { change } else { -change }).clamp(0.0, 1.0);
        self.last_draw = now;
    }

    fn draw_lens(&mut self, canvas: &mut Canvas) {
        let ((cx, cy), w, h) = (self.center, canvas.w, canvas.h);
        if self.lens <= 0.0 || cx < 0 || cy < 0 || cx >= w || cy >= h {
            return;
        }
        // Smoothstep: slow at both ends.
        let size = self.lens * self.lens * (3.0 - 2.0 * self.lens);
        let zoom = 1.0 + (LENS_ZOOM - 1.0) * size;
        let radius = (LENS_RADIUS * self.scale).min(0.35 * f64::from(w.min(h))) * (0.6 + 0.4 * size);
        if radius < 1.0 {
            return;
        }
        // The picture is changed in place, so the part that gets enlarged is copied first.
        let reach = (radius / zoom).ceil() as i32 + 2;
        let (left, top) = ((cx - reach).max(0), (cy - reach).max(0));
        let (sw, sh) = (w.min(cx + reach + 1) - left, h.min(cy + reach + 1) - top);
        self.source.clear();
        for y in top..top + sh {
            let start = y as usize * canvas.stride + left as usize;
            self.source.extend_from_slice(&canvas.pixels[start..start + sw as usize]);
        }
        let row = |y: i32| &self.source[(y * sw) as usize..((y + 1) * sw) as usize];
        // Positions in the copy as 16.16 fixed point.
        let step = (65536.0 / zoom) as i32;
        let reach = radius as i32;
        for y in (cy - reach).max(0)..=(cy + reach).min(h - 1) {
            let dy = y - cy;
            let half = (radius * radius - f64::from(dy * dy)).max(0.0).sqrt() as i32;
            let source_y = ((cy - top) << 16) + dy * step;
            let upper = (source_y >> 16).clamp(0, sh - 1);
            let (upper, lower) = (row(upper), row((upper + 1).min(sh - 1)));
            let down = (source_y >> 8 & 255) as u32;
            let (x0, x1) = ((cx - half).max(0), (cx + half).min(w - 1));
            let start = y as usize * canvas.stride;
            let target = &mut canvas.pixels[start + x0 as usize..=start + x1 as usize];
            let mut source_x = ((cx - left) << 16) + (x0 - cx) * step;
            for pixel in target {
                let col = (source_x >> 16).clamp(0, sw - 1) as usize;
                let next = (col + 1).min(sw as usize - 1);
                let across = (source_x >> 8 & 255) as u32;
                *pixel = blend(blend(upper[col], upper[next], across), blend(lower[col], lower[next], across), down);
                source_x += step;
            }
        }
        // A white rim with a dark line around it is visible on every background.
        let s = self.scale;
        canvas.ring((cx, cy), radius - 1.5 * s, radius + 3.0 * s, 0, 0.45 * size);
        canvas.ring((cx, cy), radius - 2.0 * s, radius + 1.5 * s, 0xFFFFFF, size);
    }
}

impl Canvas<'_> {
    /// Blends a smooth ring over the picture; an inner radius of 0 gives a disc.
    fn ring(&mut self, (cx, cy): Point, inner: f64, outer: f64, color: u32, opacity: f64) {
        if outer <= 0.0 || opacity <= 0.0 {
            return;
        }
        let reach = outer.ceil() as i32 + 1;
        for y in (cy - reach).max(0)..=(cy + reach).min(self.h - 1) {
            let dy = f64::from(y - cy);
            let start = y as usize * self.stride;
            for x in (cx - reach).max(0)..=(cx + reach).min(self.w - 1) {
                let distance = f64::from(x - cx).hypot(dy);
                let mut cover = (outer - distance + 0.5).clamp(0.0, 1.0);
                if inner > 0.0 {
                    cover *= (distance - inner + 0.5).clamp(0.0, 1.0);
                }
                if cover > 0.0 {
                    let pixel = &mut self.pixels[start + x as usize];
                    *pixel = blend(*pixel, color, (cover * opacity * 256.0) as u32);
                }
            }
        }
    }
}

/// `alpha` from 0 to 256.
#[inline(always)]
fn blend(under: u32, over: u32, alpha: u32) -> u32 {
    let mix = |mask: u32| {
        ((under & mask).wrapping_mul(256 - alpha).wrapping_add((over & mask).wrapping_mul(alpha)) >> 8) & mask
    };
    (under & 0xFF00_0000) | mix(0x00FF_00FF) | mix(0x0000_FF00)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn halo_and_ring() {
        let mut e = PointerEffects::new(1.0, MouseEffect::Colors);
        let size = (200, 200, 200);
        let mut p = vec![0u32; 40_000];
        e.click((100, 100), false, 0.0);
        e.draw(&mut p, size, None, None, 0.0);
        assert_eq!((p[20_100], p[20_110]), (0, LEFT_COLOR));
        p.fill(0);
        e.draw(&mut p, size, None, None, RING_TIME);
        assert!(p.iter().all(|&x| x == 0));
        e.draw(&mut p, size, Some((100, 100)), None, RING_TIME);
        assert!(p[20_100] != 0 && p[20_130] == 0);
    }

    #[test]
    fn clips_at_edges() {
        for effect in [MouseEffect::Colors, MouseEffect::Lens] {
            for at in [(0, 0), (199, 99), (-20, 50), (-5000, 9000)] {
                let mut e = PointerEffects::new(2.0, effect);
                let mut p = vec![0xFF20_2020u32; 210 * 100];
                e.click(at, true, 0.0);
                for i in 0..20 {
                    e.draw(&mut p, (200, 100, 210), Some(at), Some(RIGHT_COLOR), f64::from(i) / 10.0);
                }
                assert!(p.chunks(210).all(|r| r[200..].iter().all(|&x| x == 0xFF20_2020)), "row padding untouched");
            }
        }
    }

    #[test]
    fn colors_or_lens() {
        let n = 600;
        for (effect, colors, lens) in
            [(MouseEffect::Colors, true, false), (MouseEffect::Lens, false, true), (MouseEffect::None, false, false)]
        {
            let mut p = vec![0x0080_8080u32; n * n];
            (0..n).for_each(|y| p[y * n + 340] = 0);
            let mut e = PointerEffects::new(1.0, effect);
            e.click((300, 300), false, 0.0);
            e.draw(&mut p, (n, n, n), Some((300, 300)), Some(LEFT_COLOR), 0.3);
            assert_eq!(p.iter().any(|x| x & 255 != x >> 16 & 255), colors, "{effect:?}");
            assert_eq!(p[250 * n + 340] != 0, lens, "{effect:?}");
        }
    }

    #[test]
    fn lens_grows_shrinks_and_closes_when_the_pointer_leaves() {
        let (n, c) = (600usize, 300usize);
        let mut e = PointerEffects::new(1.0, MouseEffect::Lens);
        e.click((300, 300), false, 0.0);
        let line = |e: &mut PointerEffects, now: f64, x: i32| {
            let mut p = vec![0u32; n * n];
            (0..n).for_each(|y| p[y * n + c + 50] = 0x00_FF00);
            e.draw(&mut p, (n, n, n), Some((x, 300)), None, now);
            let score = |d: usize| {
                let v = p[c * n + c + d];
                (v >> 8 & 255) as i32 - (v & 255) as i32
            };
            (45..110).rev().max_by_key(|&d| score(d)).unwrap()
        };
        assert_eq!(line(&mut e, 0.0, 300), 50);
        assert!((60..=80).contains(&line(&mut e, LENS_GROW_TIME / 2.0, 300)));
        assert!((89..=91).contains(&line(&mut e, 0.7, 300)));
        line(&mut e, LENS_TIME, 300);
        assert_eq!(line(&mut e, LENS_TIME + LENS_GROW_TIME * 2.0, 300), 50);
        e.click((300, 300), false, 5.0);
        for (now, x) in [(5.0, 300), (5.0 + LENS_GROW_TIME, 300), (5.0 + LENS_GROW_TIME, 200)] {
            line(&mut e, now, x);
        }
        assert_eq!(line(&mut e, 5.0 + LENS_GROW_TIME * 2.0, 200), 50);
    }
}
