//! Integer rectangles in top-left image/screen coordinates and the selection math of the capture overlay.
use std::ops::BitOr;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug, Default)]
pub struct PixelRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl PixelRect {
    pub const fn new(x: i32, y: i32, w: i32, h: i32) -> Self {
        Self { x, y, w, h }
    }

    pub const fn right(self) -> i32 {
        self.x + self.w
    }

    pub const fn bottom(self) -> i32 {
        self.y + self.h
    }

    pub const fn is_empty(self) -> bool {
        self.w <= 0 || self.h <= 0
    }

    pub fn contains(self, px: f64, py: f64) -> bool {
        px >= self.x as f64 && px < self.right() as f64 && py >= self.y as f64 && py < self.bottom() as f64
    }

    pub fn intersect(self, o: Self) -> Self {
        let (x, y) = (self.x.max(o.x), self.y.max(o.y));
        Self::new(x, y, (self.right().min(o.right()) - x).max(0), (self.bottom().min(o.bottom()) - y).max(0))
    }

    pub fn union(self, o: Self) -> Self {
        if self.is_empty() {
            return o;
        }
        if o.is_empty() {
            return self;
        }
        let (x, y) = (self.x.min(o.x), self.y.min(o.y));
        Self::new(x, y, self.right().max(o.right()) - x, self.bottom().max(o.bottom()) - y)
    }

    pub fn inflate(self, by: i32) -> Self {
        Self::new(self.x - by, self.y - by, self.w + 2 * by, self.h + 2 * by)
    }

    /// Rectangle between two points, clamped to `bounds`.
    pub fn from_points(x1: f64, y1: f64, x2: f64, y2: f64, bounds: Self) -> Self {
        let left = clamp(x1.min(x2), bounds.x, bounds.right());
        let top = clamp(y1.min(y2), bounds.y, bounds.bottom());
        let right = clamp(x1.max(x2), bounds.x, bounds.right());
        let bottom = clamp(y1.max(y2), bounds.y, bounds.bottom());
        Self::new(left, top, right - left, bottom - top)
    }

    /// Moves the rectangle without letting it leave `bounds`.
    pub fn moved(self, dx: f64, dy: f64, bounds: Self) -> Self {
        Self {
            x: clamp(self.x as f64 + dx, bounds.x, bounds.x.max(bounds.right() - self.w)),
            y: clamp(self.y as f64 + dy, bounds.y, bounds.y.max(bounds.bottom() - self.h)),
            ..self
        }
    }

    /// Drags the given edges; dragging an edge past the opposite one flips the rectangle.
    pub fn resized(self, edges: Edges, dx: f64, dy: f64, bounds: Self) -> Self {
        let shift = |edge, base: i32, d: f64| base as f64 + if edges.has(edge) { d } else { 0.0 };
        Self::from_points(
            shift(Edges::LEFT, self.x, dx),
            shift(Edges::TOP, self.y, dy),
            shift(Edges::RIGHT, self.right(), dx),
            shift(Edges::BOTTOM, self.bottom(), dy),
            bounds,
        )
    }

    /// Center of the resize handle for `edges`.
    pub fn handle(self, edges: Edges) -> (f64, f64) {
        let pick = |low, high, a: i32, len: i32| {
            if edges.has(low) {
                a as f64
            } else if edges.has(high) {
                (a + len) as f64
            } else {
                a as f64 + len as f64 / 2.0
            }
        };
        (pick(Edges::LEFT, Edges::RIGHT, self.x, self.w), pick(Edges::TOP, Edges::BOTTOM, self.y, self.h))
    }

    /// Right-aligns a toolbar under the rectangle; without room it goes above, then inside.
    pub fn place_toolbar(self, w: f64, h: f64, gap: f64, monitor: Self) -> (f64, f64) {
        let max_x = (monitor.right() as f64 - w).max(monitor.x as f64);
        let x = (self.right() as f64 - w).max(monitor.x as f64).min(max_x);
        let mut y = self.bottom() as f64 + gap;
        if y + h > monitor.bottom() as f64 {
            y = self.y as f64 - gap - h;
        }
        if y < monitor.y as f64 {
            y = self.bottom().min(monitor.bottom()) as f64 - gap - h;
        }
        (x, y.max(monitor.y as f64))
    }
}

fn clamp(value: f64, min: i32, max: i32) -> i32 {
    (value.round() as i32).max(min).min(max)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Edges(pub u8);

impl Edges {
    pub const LEFT: Self = Self(1);
    pub const TOP: Self = Self(2);
    pub const RIGHT: Self = Self(4);
    pub const BOTTOM: Self = Self(8);
    pub const HANDLES: [Self; 8] = [Self(3), Self(2), Self(6), Self(1), Self(4), Self(9), Self(8), Self(12)];

    pub const fn has(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }
}

impl BitOr for Edges {
    type Output = Self;
    fn bitor(self, o: Self) -> Self {
        Self(self.0 | o.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const DESKTOP: PixelRect = PixelRect::new(-1920, 0, 3840, 1080);

    #[test]
    fn from_points_normalizes_and_clamps() {
        assert_eq!(PixelRect::from_points(100., 200., 10., 20., DESKTOP), PixelRect::new(10, 20, 90, 180));
        assert_eq!(PixelRect::from_points(-5000., -5., 10., 5000., DESKTOP), PixelRect::new(-1920, 0, 1930, 1080));
    }

    #[test]
    fn move_keeps_size_and_bounds() {
        let s = PixelRect::new(100, 100, 400, 300);
        assert_eq!(s.moved(-10., 30., DESKTOP), PixelRect::new(90, 130, 400, 300));
        assert_eq!(s.moved(9999., 9999., DESKTOP), PixelRect::new(1520, 780, 400, 300));
        assert_eq!(s.moved(-9999., -9999., DESKTOP), PixelRect::new(-1920, 0, 400, 300));
    }

    #[test]
    fn resize_changes_dragged_edges_and_flips() {
        let s = PixelRect::new(100, 100, 200, 200);
        assert_eq!(s.resized(Edges::RIGHT, 50., 999., DESKTOP), PixelRect::new(100, 100, 250, 200));
        assert_eq!(s.resized(Edges::LEFT | Edges::TOP, -20., -10., DESKTOP), PixelRect::new(80, 90, 220, 210));
        assert_eq!(s.resized(Edges::LEFT, 250., 0., DESKTOP), PixelRect::new(300, 100, 50, 200));
    }

    #[test]
    fn toolbar_prefers_below_then_above_then_inside() {
        let m = PixelRect::new(0, 0, 1920, 1080);
        assert_eq!(PixelRect::new(400, 200, 600, 400).place_toolbar(500., 40., 8., m), (500., 608.));
        assert_eq!(PixelRect::new(400, 700, 600, 380).place_toolbar(500., 40., 8., m), (500., 652.));
        assert_eq!(m.place_toolbar(500., 40., 8., m), (1420., 1032.));
        assert_eq!(PixelRect::new(0, 0, 50, 100).place_toolbar(500., 40., 8., m), (0., 108.));
    }

    #[test]
    fn set_operations() {
        let a = PixelRect::new(0, 0, 10, 10);
        let b = PixelRect::new(5, 5, 10, 10);
        assert_eq!(a.intersect(b), PixelRect::new(5, 5, 5, 5));
        assert_eq!(a.union(b), PixelRect::new(0, 0, 15, 15));
        assert!(a.intersect(PixelRect::new(20, 20, 5, 5)).is_empty());
    }
}
