//! The synthetic pages of the Swift test suite, with the same expected shifts and heights.
use minimalad_capture::{Mismatch, Step, Stitcher};

fn px(r: usize, g: usize, b: usize) -> u32 {
    0xFF00_0000 | ((b & 255) << 16 | (g & 255) << 8 | (r & 255)) as u32
}

fn page(w: usize, h: usize, f: impl Fn(usize, usize) -> u32) -> Vec<u32> {
    (0..w * h).map(|i| f(i % w, i / w)).collect()
}

fn slice(page: &[u32], w: usize, top: usize, h: usize) -> Vec<u32> {
    page[top * w..(top + h) * w].to_vec()
}

fn pattern(w: usize, h: usize) -> Vec<u32> {
    page(w, h, |x, y| {
        let block = y / 8;
        let stripe = (x + block * 17) % 29 < 14;
        let r = block * 37 + if stripe { 40 } else { 190 };
        let g = block * 71 + x * 3 + if stripe { 180 } else { 30 };
        px(r, g, block * 113 + y % 8 * 20)
    })
}

fn paint(
    f: &mut [u32],
    w: usize,
    xs: std::ops::Range<usize>,
    ys: std::ops::Range<usize>,
    c: impl Fn(usize, usize) -> u32,
) {
    for y in ys {
        for x in xs.clone() {
            f[y * w + x] = c(x, y);
        }
    }
}

#[test]
fn joins_frames_resizes_and_reproduces_the_page() {
    let (w, h) = (120, 100);
    let full = page(w, 300, |x, y| {
        let v = if y % 7 == 0 || y % 11 == 0 { (y * 19 + x * 7) & 255 } else { (y * 3 + 20) & 127 };
        px(v, v + y * 13, v + x * 5)
    });
    let mut s = Stitcher::new(w, h, &slice(&full, w, 0, h));
    assert_eq!(s.add(&slice(&full, w, 0, h), 0, 1.0), Step::Unchanged);
    for (top, shift, height) in [(40, 40, 140), (85, 45, 185)] {
        assert_eq!(s.add(&slice(&full, w, top, h), 0, 1.0), Step::Added);
        assert_eq!((s.last_shift, s.height), (shift, height));
    }
    s.resize(&slice(&full, w, 85, 120), 120);
    assert_eq!(s.height, 205);
    let mut out = vec![0; 205 * w];
    s.copy_rows(0, &mut out);
    assert!(out == full[..205 * w]);
}

#[test]
fn packed_parts_are_restored_exactly() {
    let (w, h) = (100, 80);
    let full = page(w, 600, |x, y| {
        let v = if y % 5 == 0 || y % 9 == 0 { (y * 23 + x * 11) & 255 } else { (y * 7 + 40) & 127 };
        px(v, v + y * 5, v + x * 3)
    });
    let mut s = Stitcher::new(w, h, &slice(&full, w, 0, h));
    for i in 1..=10 {
        assert_eq!(s.add(&slice(&full, w, i * 40, h), 0, 1.0), Step::Added);
    }
    assert_eq!(s.height, 480);
    let mut out = vec![0; 480 * w];
    s.copy_rows(0, &mut out);
    assert!(out == full[..480 * w]);
    let mut middle = vec![0; 100 * w];
    s.copy_rows(33, &mut middle);
    assert!(middle == full[33 * w..133 * w]);
}

#[test]
fn explains_scrolling_up_and_changed_content() {
    let (w, h) = (120, 120);
    let full = pattern(w, 320);
    let mut s = Stitcher::new(w, h, &slice(&full, w, 0, h));
    let f1 = slice(&full, w, 60, h);
    assert_eq!(s.add(&f1, 60, 0.85), Step::Added);
    let up = slice(&full, w, 10, h);
    assert_eq!(s.add(&up, 0, 0.85), Step::NoOverlap);
    assert_eq!(s.explain(&up, 0.85), Mismatch::ScrolledUp);
    let mut modified = f1.clone();
    paint(&mut modified, w, 40..80, 40..70, |x, y| f1[y * w + x] ^ 0x00FF_FFFF);
    if s.add(&modified, 0, 0.85) == Step::NoOverlap {
        assert_eq!(s.explain(&modified, 0.6), Mismatch::ContentChanged);
    }
    assert_eq!(s.add(&slice(&full, w, 120, h), 60, 0.85), Step::Added);
    assert_eq!(s.height, 240);
}

#[test]
fn floating_banner() {
    let (w, h) = (140, 140);
    let full = pattern(w, 360);
    let frame = |top| {
        let mut f = slice(&full, w, top, h);
        paint(&mut f, w, 15..w - 15, 20..55, |_, _| px(20, 35, 60));
        f
    };
    let mut s = Stitcher::new(w, h, &frame(0));
    for top in [50, 100] {
        assert_eq!(s.add(&frame(top), 50, 0.85), Step::Added);
        assert_eq!(s.last_shift, 50);
    }
    assert_eq!(s.height, 240);
}

#[test]
fn animated_ads_with_a_wrong_expected_shift() {
    let (w, h) = (160, 180);
    let full = pattern(w, 480);
    let frame = |top, seed: usize| {
        let mut f = slice(&full, w, top, h);
        paint(&mut f, w, 0..w, 0..14, |_, _| px(240, 244, 250));
        paint(&mut f, w, 8..w - 8, h - 52..h, |x, y| {
            let band = (y + seed * 11) % 6 < 3;
            let (r, b) = if band { (230, 40) } else { (25, 210) };
            px(seed * 53 + r, seed * 97 + x % 15 * 14, seed * 31 + b)
        });
        paint(&mut f, w, 10..w - 10, 44..76, |x, y| {
            if (x + y * 3 + seed * 7) % 10 < 5 {
                px(seed * 80, 220, 30)
            } else {
                px(15, seed * 45, 240)
            }
        });
        f
    };
    let mut s = Stitcher::new(w, h, &frame(0, 1));
    assert_eq!((s.add(&frame(52, 2), 75, 0.9), s.last_shift), (Step::Added, 52));
    assert_eq!((s.add(&frame(108, 3), 35, 0.9), s.last_shift), (Step::Added, 56));
    assert_eq!(s.height, 288);
}

#[test]
fn large_bottom_ad_is_not_repeated() {
    let (w, h) = (160, 200);
    let full = pattern(w, 340);
    let ad = px(24, 28, 36);
    let frame = |top, seed: usize| {
        let mut f = slice(&full, w, top, h);
        paint(&mut f, w, 0..w, 0..14, |_, _| px(245, 247, 250));
        let badge = |x: usize| if (x + seed * 19) % 24 < 12 { px(250, 180, 40) } else { px(40, 60, 200) };
        paint(&mut f, w, 0..w, 94..130, |x, _| badge(x));
        paint(&mut f, w, 4..w - 4, 130..h - 8, |_, _| ad);
        paint(&mut f, w, 4..w - 4, h - 8..h, |x, _| px(if (x + seed * 7) % 8 < 4 { 255 } else { 20 }, 80, 40));
        f
    };
    let mut s = Stitcher::new(w, h, &frame(0, 1));
    assert_eq!((s.add(&frame(60, 2), 60, 0.95), s.last_shift), (Step::Added, 60));
    assert_eq!((s.add(&frame(92, 3), 60, 1.0), s.last_shift), (Step::Added, 32));
    assert_eq!(s.height, 292);
    let mut rows = vec![0; w * 20];
    s.copy_rows(120, &mut rows);
    assert!(rows.iter().filter(|&&p| p == ad).count() < w * 2);
}

#[test]
fn marquee_on_a_sparse_page() {
    let (w, h) = (220, 220);
    let mut full = vec![px(250, 250, 250); w * 620];
    for line in 0..28 {
        let y = 20 + line * 20;
        if (230..=330).contains(&y) {
            continue;
        }
        let start = 20 + line * 19 % 40;
        let end = (w - 10).min(start + 40 + line * 37 % 120);
        for x in (start..end).filter(|x| (x + line * 5) % (6 + line % 4) < 4) {
            paint(&mut full, w, x..x + 1, y..y + 3, |_, _| px(45, 55, 70));
        }
    }
    let frame = |top: usize, offset: usize| {
        let mut f = slice(&full, w, top, h);
        for y in (0..h).filter(|y| (240..320).contains(&(top + y))) {
            let ly = top + y - 240;
            paint(&mut f, w, 0..w, y..y + 1, |x, _| {
                let sx = (x + offset) % 64;
                let pill = (16..64).contains(&ly) && (4..58).contains(&sx);
                let border = pill && (ly <= 18 || ly >= 61 || sx <= 6 || sx >= 55);
                let logo = pill && !border && (sx + ly * 3) % 7 < 3 && ly % 6 < 3;
                if border || logo {
                    px(15, 15, 20)
                } else {
                    px(250, 250, 252)
                }
            });
        }
        f
    };
    let tops = [0, 70, 145, 215, 290, 360, 400];
    let mut s = Stitcher::new(w, h, &frame(0, 0));
    for i in 1..tops.len() {
        assert_eq!(s.add(&frame(tops[i], i * 23), 75, 0.9), Step::Added, "at {}", tops[i]);
        assert_eq!(s.last_shift, tops[i] - tops[i - 1]);
    }
    assert_eq!(s.height, 620);
}

#[test]
fn one_heading_above_a_huge_marquee() {
    let (w, h) = (360, 220);
    let blank = px(250, 250, 250);
    let full = page(w, 540, |x, y| {
        let heading = (120..240).contains(&x) && (210..226).contains(&y);
        if heading && (x * 7 + y * 13) % 11 < 5 && x % 9 < 7 {
            return px(65, 72, 85);
        }
        if (150..210).contains(&x) && (70..96).contains(&y) {
            return px(25, 28, 35);
        }
        if (395..505).contains(&y) && (y - 395) % 22 < 10 && (40..200).contains(&x) {
            let line = (y - 395) / 22;
            if (x + line * 17 + y * 5) % 9 < 4 {
                return px(55, 60, 72);
            }
        }
        blank
    });
    let frame = |top: usize, offset: usize| {
        let mut f = slice(&full, w, top, h);
        for y in (0..h).filter(|y| (245..325).contains(&(top + y))) {
            let ly = top + y - 245;
            paint(&mut f, w, 0..w, y..y + 1, |x, _| {
                let (sx, id) = ((x + offset) % 72, (x + offset) / 72 % 5);
                let pill = (10..70).contains(&ly) && (4..66).contains(&sx);
                let border = pill && (ly == 10 || ly == 69 || sx == 4 || sx == 65);
                let icon = (10..24).contains(&sx) && (22 + id * 3..46 + id * 2).contains(&ly) && (sx + id * 3) % 4 < 2;
                let word = (28..60).contains(&sx) && [30, 36, 44].contains(&ly) && (sx + id * 5) % 6 < 4;
                if border || pill && (icon || word) {
                    px(18, 20, 26)
                } else {
                    px(250, 250, 252)
                }
            });
        }
        f
    };
    let tops = [40, 115, 185, 250, 320];
    let mut s = Stitcher::new(w, h, &frame(tops[0], 0));
    for i in 1..tops.len() {
        assert_eq!(s.add(&frame(tops[i], i * 29), 70, 0.9), Step::Added, "at {}", tops[i]);
        assert_eq!(s.last_shift, tops[i] - tops[i - 1]);
    }
    assert_eq!(s.height, h + 280);
}
