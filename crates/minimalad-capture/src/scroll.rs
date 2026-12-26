//! Steers a scrolling screenshot: scrolls, waits, joins and recovers. It runs on its own thread and may block.
use crate::{matching::same, Mismatch, Step, Stitcher};
use minimalad_core::K;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

/// Longest picture in pixels, and the longest that still fits an image file.
const MAX_PIXELS: usize = 500_000_000;
pub const MAX_IMAGE_PIXELS: usize = 50_000_000;
/// Share of the area that may stand still while the rest scrolls.
const STILL: f64 = 0.88;
/// Places in the area where the wheel can be turned.
pub const SPOTS: usize = 6;

pub struct Frame {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u32>,
}

/// What the user asked for while the capture runs.
#[derive(Default)]
pub struct Signals {
    /// Stop scrolling, and let the user adjust the end.
    pub stop: AtomicBool,
    pub finish: AtomicBool,
    /// Scroll on after adjusting.
    pub resume: AtomicBool,
    /// The lower edge is being dragged.
    pub dragging: AtomicBool,
    pub resized: AtomicBool,
}

/// The scrolled area on the screen.
pub trait Page {
    fn frame(&mut self) -> Option<Frame>;
    /// Height of the area in pixels, also while it is dragged.
    fn area_height(&self) -> usize;
    /// Moves the pointer to one of the [`SPOTS`].
    fn point_at(&mut self, spot: usize);
    /// Turns the wheel at the current spot, down for positive lines.
    fn scroll(&mut self, lines: i32);
    fn pointer_inside(&self) -> bool;
    fn may_scroll(&self) -> bool;
    fn pause(&mut self, ms: u64);
    fn show(&mut self, status: K, hint: K, size: (usize, usize), adjusting: bool);
    fn signals(&self) -> &Signals;
}

/// Positions of the spots for an area of this size. They avoid the middle, where inner boxes and ads scroll, and
/// the edges, where fixed bars are.
pub fn spots(w: f64, h: f64) -> [(f64, f64); SPOTS] {
    let side = (w / 5.0).min(20.0);
    let (upper, middle, lower) = (h * 0.25, h * 0.44, h * 0.56);
    [(side, middle), (w - side, middle), (side, upper), (w / 2.0, upper), (w / 2.0, middle), (w - side, lower)]
}

pub fn fits_image(s: &Stitcher) -> bool {
    s.width * s.height <= MAX_IMAGE_PIXELS
}

struct Session<'a, P: Page> {
    page: &'a mut P,
    s: Stitcher,
    spot: Option<usize>,
    /// Pixels per line of the wheel, 0 while unknown.
    line: f64,
    still: f64,
}

/// Runs until the user is done. The second value tells why the picture may be incomplete.
pub fn run(page: &mut impl Page) -> Option<(Stitcher, Option<K>)> {
    let first = page.frame().filter(|f| f.width > 0 && f.height > 1)?;
    let s = Stitcher::new(first.width, first.height, &first.pixels);
    let mut session = Session { page, s, spot: None, line: 0.0, still: 0.0 };
    let mut note = None;
    if session.page.may_scroll() {
        loop {
            let signals = session.page.signals();
            signals.resume.store(false, Relaxed);
            signals.stop.store(signals.finish.load(Relaxed), Relaxed);
            note = session.auto();
            if !session.finished() {
                note = session.manual(note, false);
            }
            if session.finished() {
                break;
            }
        }
    } else {
        // The user may allow scrolling meanwhile and then continue automatically.
        note = session.manual(note, true);
        while !session.finished() {
            session.page.signals().resume.store(false, Relaxed);
            session.page.signals().stop.store(false, Relaxed);
            note = session.auto();
            if !session.finished() {
                note = session.manual(note, false);
            }
        }
    }
    let mut s = session.s;
    s.finish();
    Some((s, note))
}

impl<P: Page> Session<'_, P> {
    fn finished(&self) -> bool {
        self.page.signals().finish.load(Relaxed)
    }

    fn stopped(&self) -> bool {
        self.finished() || self.page.signals().stop.load(Relaxed)
    }

    fn show(&mut self, status: K, hint: K, adjusting: bool) {
        self.page.show(status, hint, (self.s.width, self.s.height), adjusting);
    }

    fn is_full(&self) -> bool {
        self.s.width * self.s.height >= MAX_PIXELS
    }

    fn frame(&mut self) -> Option<Vec<u32>> {
        let f = self.page.frame()?;
        (f.width == self.s.width && f.height == self.s.frame_height).then_some(f.pixels)
    }

    /// Waits until most of the picture stands still. Animations may go on.
    fn settled(&mut self) -> Option<Vec<u32>> {
        self.page.pause(170);
        let mut last = self.frame()?;
        let mut calm = 0;
        for _ in 0..7 {
            if self.stopped() || calm == 2 {
                break;
            }
            self.page.pause(50);
            let Some(now) = self.frame() else { break };
            calm = if mostly_same(&last, &now) { calm + 1 } else { 0 };
            last = now;
        }
        Some(last)
    }

    fn add(&mut self, frame: &[u32], expected: usize, max_still: f64) -> Step {
        let step = self.s.add(frame, expected, max_still);
        // An animation at the end of a page is not a scroll.
        if step == Step::NoOverlap && self.s.explain(frame, max_still) == Mismatch::ContentChanged {
            return Step::Unchanged;
        }
        step
    }

    /// Scrolls and joins what comes into view.
    fn advance(&mut self, lines: i32, expected: usize, max_still: f64) -> Option<(Step, Vec<u32>)> {
        self.page.scroll(lines);
        let frame = self.settled()?;
        Some((self.add(&frame, expected, max_still), frame))
    }

    fn move_to(&mut self, spot: usize, wait: u64) {
        self.page.point_at(spot);
        self.page.pause(wait);
    }

    /// Finds a place where the wheel scrolls the page and not something inside it.
    fn find_spot(&mut self) -> bool {
        for spot in 0..SPOTS {
            if self.stopped() {
                return false;
            }
            self.move_to(spot, 60);
            if let Some((Step::Added, _)) = self.advance(4, 0, STILL) {
                self.spot = Some(spot);
                self.line = self.s.last_shift as f64 / 4.0;
                self.still = self.s.last_still;
                return true;
            }
        }
        false
    }

    /// Something may have scrolled under the pointer that takes the wheel for itself, so other places are tried.
    fn try_elsewhere(&mut self, lines: i32, tries: usize) -> Step {
        let current = self.spot.unwrap_or(0);
        for spot in (0..SPOTS).filter(|s| *s != current).take(tries) {
            if self.stopped() {
                break;
            }
            self.move_to(spot, 45);
            match self.advance(lines, 0, 1.0) {
                Some((Step::Added, _)) => {
                    self.spot = Some(spot);
                    return Step::Added;
                }
                Some((Step::Partial, _)) => {
                    // Put the inner box back.
                    self.page.scroll(-lines);
                    self.settled();
                }
                _ => {}
            }
        }
        self.move_to(current, 45);
        Step::Unchanged
    }

    /// The end of the picture was lost: goes back in small steps until it is found, then forward again.
    fn recover(&mut self, frame: &[u32], lines: i32) -> Step {
        let mut step = Step::NoOverlap;
        let small = (lines / 3).max(1);
        let mut back = 0;
        if self.s.explain(frame, 0.9) != Mismatch::ScrolledUp {
            for _ in 0..3 {
                if step != Step::NoOverlap || self.stopped() {
                    break;
                }
                back += small;
                let Some((s, _)) = self.advance(-small, 0, 1.0) else { break };
                step = s;
            }
        }
        let mut down = 0;
        while matches!(step, Step::NoOverlap | Step::Unchanged) && down < lines.max(back + lines) && !self.stopped() {
            down += small;
            let Some((s, _)) = self.advance(small, 0, 1.0) else { break };
            if s == Step::Added {
                step = s;
            }
        }
        step
    }

    fn auto(&mut self) -> Option<K> {
        self.move_to(self.spot.unwrap_or(0), 80);
        self.show(K::ShotScrollRunning, K::ShotScrollRunningHint, false);
        if self.spot.is_none() && !self.find_spot() {
            return (!self.stopped()).then_some(K::ShotScrollNotMoved);
        }
        let mut idle = 0;
        let mut lost = false;
        while !self.stopped() {
            if self.is_full() {
                return Some(K::ShotScrollLimit);
            }
            if !self.page.pointer_inside() {
                self.show(K::ShotScrollRunning, K::ShotScrollPaused, false);
                self.page.pause(100);
                continue;
            }
            let fits = fits_image(&self.s);
            let hint = if fits { K::ShotScrollRunningHint } else { K::ShotScrollPdfHint };
            self.show(K::ShotScrollRunning, hint, false);
            // Moves by less than half of the moving part, so that changing ads still leave enough to compare.
            let moving = 1.0 - self.still.min(0.7);
            let target = self.s.frame_height as f64 * 0.4 * moving;
            let lines = if self.line > 2.0 { ((target / self.line).round() as i32).clamp(2, 14) } else { 5 };
            let expected = (f64::from(lines) * self.line) as usize;
            let Some((mut step, frame)) = self.advance(lines, expected, STILL) else { break };
            let exact = step == Step::Added;
            if step == Step::Partial {
                // Either an inner box, or a page with large fixed bars.
                step = self.try_elsewhere((lines / 2).max(1), 2);
                if step != Step::Added {
                    step = self.add(&frame, 0, 1.0);
                }
            }
            if step == Step::NoOverlap {
                // The layout may have moved by itself.
                step = self.add(&frame, 0, 0.95);
            }
            if step == Step::NoOverlap {
                lost = true;
                step = self.recover(&frame, lines);
            }
            if step == Step::Unchanged && idle == 0 && !self.stopped() {
                step = self.try_elsewhere(lines, 3);
            }
            match step {
                Step::Added => {
                    (idle, lost) = (0, false);
                    self.still = self.s.last_still;
                    let measured = self.s.last_shift as f64 / f64::from(lines);
                    if exact && measured > 2.0 {
                        self.line = if self.line > 0.0 { 0.65 * self.line + 0.35 * measured } else { measured };
                    }
                }
                Step::NoOverlap => return Some(K::ShotScrollLost),
                Step::Partial | Step::Unchanged => {
                    idle += 1;
                    if idle >= 2 {
                        return lost.then_some(K::ShotScrollLost);
                    }
                }
            }
        }
        None
    }

    /// Follows the user's own scrolling and the dragged lower edge, until they are done or want to go on.
    fn manual(&mut self, mut note: Option<K>, only_manual: bool) -> Option<K> {
        let status = match note {
            Some(K::ShotScrollLimit) => K::ShotScrollFull,
            Some(K::ShotScrollLost) => K::ShotScrollBroken,
            Some(K::ShotScrollNotMoved) => K::ShotScrollStill,
            _ if only_manual => K::ShotScrollRunning,
            _ if self.stopped() => K::ShotScrollStopped,
            _ => K::ShotScrollAtEnd,
        };
        let usual = if only_manual { K::ShotScrollNeedAxHint } else { K::ShotScrollAdjustHint };
        self.show(status, usual, true);
        let mut aligned = note != Some(K::ShotScrollLost);
        let mut problem = K::ShotScrollBackHint;
        let mut last = Vec::new();
        while !self.finished() && !self.page.signals().resume.load(Relaxed) {
            self.page.pause(80);
            if self.page.signals().dragging.load(Relaxed) {
                let height = (self.s.height + self.page.area_height()).saturating_sub(self.s.frame_height).max(1);
                self.page.show(K::ShotScrollStopped, usual, (self.s.width, height), true);
                continue;
            }
            if self.page.signals().resized.swap(false, Relaxed) {
                if aligned {
                    if let Some(f) = self.page.frame().filter(|f| f.width == self.s.width && f.height > 1) {
                        self.s.resize(&f.pixels, f.height);
                        note = None;
                    }
                }
                self.show(K::ShotScrollStopped, if aligned { usual } else { problem }, true);
                last.clear();
                continue;
            }
            let Some(frame) = self.frame() else { continue };
            if frame == last {
                continue;
            }
            if self.is_full() {
                note = Some(K::ShotScrollLimit);
                self.show(K::ShotScrollFull, usual, true);
                last = frame;
                continue;
            }
            match self.s.add(&frame, 0, 0.9) {
                Step::Added => {
                    (note, aligned) = (None, true);
                    let hint = if fits_image(&self.s) { usual } else { K::ShotScrollPdfHint };
                    self.show(K::ShotScrollStopped, hint, true);
                }
                Step::NoOverlap => {
                    let why = self.s.explain(&frame, 0.9);
                    // Changed content is still at the right position.
                    aligned = why == Mismatch::ContentChanged;
                    problem = match why {
                        Mismatch::ScrolledUp => K::ShotScrollUpHint,
                        Mismatch::ContentChanged => K::ShotScrollChangedHint,
                        Mismatch::Unknown => K::ShotScrollBackHint,
                    };
                    self.show(K::ShotScrollStopped, problem, true);
                }
                Step::Partial => {
                    aligned = true;
                    self.show(K::ShotScrollStopped, K::ShotScrollInnerHint, true);
                }
                Step::Unchanged => aligned = true,
            }
            last = frame;
        }
        note
    }
}

fn mostly_same(a: &[u32], b: &[u32]) -> bool {
    let step = (a.len() / 2000).max(1);
    let pairs = a.iter().zip(b).step_by(step);
    let tested = pairs.len();
    let equal = pairs.filter(|(p, q)| same(**p, **q, 8)).count();
    a.len() == b.len() && equal as f64 >= tested as f64 * STILL
}

#[cfg(test)]
mod tests {
    use super::*;

    const W: usize = 300;
    const H: usize = 400;
    const HEADER: usize = 40;

    /// A page with a fixed header, whose wheel does nothing at the first `dead` spots.
    struct Fake {
        content: Vec<u32>,
        rows: usize,
        top: usize,
        view: usize,
        dead: usize,
        spot: usize,
        allowed: bool,
        signals: Signals,
        /// Pauses left while adjusting, and rows to scroll by hand in each.
        patience: usize,
        by_hand: usize,
        adjusting: bool,
        shown: Vec<K>,
    }

    fn fake(rows: usize) -> Fake {
        let mut seed = 7u32;
        let mut content = vec![0xFFFF_FFFF; W * rows];
        for block in 0..rows / 14 {
            for x in 10..W - 10 {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                if seed >> 30 == 0 {
                    (0..8).for_each(|y| content[(block * 14 + y) * W + x] = 0xFF00_0000 | seed >> 9);
                }
            }
        }
        Fake {
            content,
            rows,
            top: 0,
            view: H,
            dead: 0,
            spot: 0,
            allowed: true,
            signals: Signals::default(),
            patience: 5,
            by_hand: 0,
            adjusting: false,
            shown: Vec::new(),
        }
    }

    impl Fake {
        fn moved(&mut self, by: isize) {
            self.top = self.top.saturating_add_signed(by).min(self.rows + HEADER - self.view);
        }
    }

    impl Page for Fake {
        fn frame(&mut self) -> Option<Frame> {
            let mut pixels = vec![0xFF33_6699; W * HEADER];
            pixels.extend(&self.content[self.top * W..(self.top + self.view - HEADER) * W]);
            Some(Frame { width: W, height: self.view, pixels })
        }
        fn area_height(&self) -> usize {
            self.view
        }
        fn point_at(&mut self, spot: usize) {
            self.spot = spot;
        }
        fn scroll(&mut self, lines: i32) {
            if self.spot >= self.dead {
                self.moved(lines as isize * 23);
            }
        }
        fn pointer_inside(&self) -> bool {
            true
        }
        fn may_scroll(&self) -> bool {
            self.allowed
        }
        fn pause(&mut self, _: u64) {
            if self.adjusting {
                self.moved(self.by_hand as isize);
                self.patience -= 1;
                self.signals.finish.store(self.patience == 0, Relaxed);
            }
        }
        fn show(&mut self, status: K, _: K, _: (usize, usize), adjusting: bool) {
            self.adjusting = adjusting;
            if self.shown.last() != Some(&status) {
                self.shown.push(status);
            }
        }
        fn signals(&self) -> &Signals {
            &self.signals
        }
    }

    fn check(f: &mut Fake, rows: usize) {
        let (mut s, note) = run(f).unwrap();
        assert_eq!((note, s.height), (None, rows + HEADER));
        let mut all = vec![0; W * s.height];
        s.copy_rows(0, &mut all);
        assert!(all[W * HEADER..] == f.content[..rows * W], "the joined picture differs from the page");
    }

    #[test]
    fn scrolls_to_the_end() {
        let mut f = fake(5000);
        check(&mut f, 5000);
        assert_eq!(f.shown, [K::ShotScrollRunning, K::ShotScrollAtEnd]);
        // The wheel does nothing at the first places.
        let mut f = fake(2000);
        f.dead = 3;
        check(&mut f, 2000);
    }

    #[test]
    fn follows_the_user() {
        let mut f = fake(3000);
        (f.allowed, f.by_hand, f.patience) = (false, 90, 11);
        check(&mut f, 90 * 11 + H - HEADER);
    }

    #[test]
    fn reports_an_area_that_does_not_scroll() {
        let mut f = fake(2000);
        f.dead = SPOTS;
        let (s, note) = run(&mut f).unwrap();
        assert_eq!((s.height, note), (H, Some(K::ShotScrollNotMoved)));
    }

    #[test]
    fn stopping_early_and_a_taller_area() {
        let mut f = fake(3000);
        f.signals.stop.store(true, Relaxed);
        f.allowed = false;
        f.signals.resized.store(true, Relaxed);
        let first = f.frame().unwrap();
        assert_eq!(first.height, H);
        f.patience = 3;
        let (s, _) = run(&mut f).unwrap();
        assert_eq!(s.height, H);
    }
}
