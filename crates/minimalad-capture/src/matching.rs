//! Finds how far the content moved between two frames. Candidate shifts are scored in parallel.
use rayon::prelude::*;

pub const COLOR: i32 = 10;
pub const EDGE: i32 = 24;
const MAX_SAMPLES: usize = 6000;
pub const MIN_SAMPLES: usize = 30;
const MIN_SCORE: f64 = 0.75;
// A large floating or animated ad hides much of what both frames show. A clear unique peak still matches cleanly.
const MIN_CLEAR_SCORE: f64 = 0.10;
const MIN_CLEAR_MATCHES: usize = 45;
const MIN_CLEAR_ROWS: usize = 10;

/// Whether the color channels of two pixels differ by at most `tolerance`. Alpha is ignored.
#[inline(always)]
pub fn same(p: u32, q: u32, tolerance: i32) -> bool {
    let near = |shift: u32| ((p >> shift & 0xFF) as i32 - (q >> shift & 0xFF) as i32).abs() <= tolerance;
    near(0) & near(8) & near(16)
}

/// Whether `color` lies between the pixel and its vertical neighbors, as happens after scrolling by half a pixel.
fn between_rows(pixels: &[u32], i: usize, w: usize, color: u32) -> bool {
    let middle = pixels[i];
    let above = if i >= w { pixels[i - w] } else { middle };
    let below = pixels.get(i + w).copied().unwrap_or(middle);
    [0, 8, 16].into_iter().all(|bits| {
        let c = |p: u32| (p >> bits & 0xFF) as i32;
        let (m, u, d, v) = (c(middle), c(above), c(below), c(color));
        v >= m.min(u).min(d) - COLOR && v <= m.max(u).max(d) + COLOR
    })
}

pub struct Frames<'a> {
    pub before: &'a [u32],
    pub after: &'a [u32],
    pub w: usize,
    pub h: usize,
    /// Sampled edge pixels of `after` that changed, in ascending order.
    pub changed: &'a [usize],
    pub expected: usize,
}

#[derive(Clone, Copy)]
struct Band {
    first_row: usize,
    after_end: usize,
    before_end: usize,
    restricted: bool,
}

impl Frames<'_> {
    /// Whether the pixel at `i` in `after`, and the one above it, were `offset` pixels further on in `before`.
    #[inline(always)]
    fn fits(&self, i: usize, offset: usize, exact: bool) -> bool {
        let (a, b, w) = (self.before, self.after, self.w);
        if exact {
            same(b[i], a[i + offset], COLOR) && same(b[i - w], a[i + offset - w], COLOR)
        } else {
            between_rows(a, i + offset, w, b[i]) && between_rows(a, i + offset - w, w, b[i - w])
        }
    }

    /// The shift in rows, or 0 when there is no reliable one.
    pub fn find(&self, footer: usize) -> usize {
        if self.changed.len() < MIN_SAMPLES {
            return 0;
        }
        let (w, h) = (self.w, self.h);
        let end = (h - footer) * w;
        let margin = h / 8;
        let inner = end.saturating_sub(margin * w);
        let band = |first_row, after_end, before_end, restricted| Band { first_row, after_end, before_end, restricted };
        // The restricted bands isolate cleanly scrolling text when a marquee or an animated ad dominates elsewhere.
        let bands = [
            band(margin, inner, inner, false),
            band(0, end, end, false),
            band(margin, end.min(h * 5 / 8 * w), end, true),
            band(h * 3 / 8, end, end, true),
            band(0, end.min(h * 2 / 5 * w), end, true),
            band(h * 3 / 5, end, end, true),
        ];
        for exact in [true, false] {
            for b in bands.iter().filter(|b| b.after_end > (b.first_row + 16) * w) {
                let shift = self.match_band(*b, exact);
                if shift > 0 {
                    return shift;
                }
            }
            let shift = self.match_rows(end, exact);
            if shift > 0 {
                return shift;
            }
        }
        0
    }

    fn match_band(&self, band: Band, exact: bool) -> usize {
        let h = self.h;
        let range = band.first_row * self.w..band.after_end;
        let total = self.changed.len();
        let (stride, needed) = if band.restricted {
            // Density inside this band only, so that a noisy marquee elsewhere does not starve sparse text here.
            let inside = self.changed.iter().filter(|i| range.contains(i)).count();
            if inside < MIN_SAMPLES / 2 {
                return 0;
            }
            let stride = (inside / MAX_SAMPLES).max(1);
            (stride, (inside / stride / 12).clamp(MIN_SAMPLES / 2, 40))
        } else {
            let stride = (total / MAX_SAMPLES).max(1);
            (stride, (total / stride / 20).max(MIN_SAMPLES / 2))
        };
        let samples: Vec<usize> = self.changed.iter().step_by(stride).copied().filter(|i| range.contains(i)).collect();
        let (scores, matches): (Vec<f64>, Vec<usize>) = (0..h)
            .into_par_iter()
            .with_min_len(16)
            .map(|shift| {
                let offset = shift * self.w;
                let tested = samples.partition_point(|i| i + offset < band.before_end);
                if shift == 0 || tested < needed {
                    return (0.0, 0);
                }
                let matched = samples[..tested].iter().filter(|&&i| self.fits(i, offset, exact)).count();
                (matched as f64 / tested as f64, matched)
            })
            .unzip();
        let best = scores.iter().copied().fold(0.0, f64::max);
        if best < MIN_SCORE {
            return if exact { self.clear_peak(&samples, band.before_end, &scores, &matches) } else { 0 };
        }
        let mut found = 0usize;
        for (shift, &score) in scores.iter().enumerate().take(h).skip(1) {
            let nearer = found == 0 || shift.abs_diff(self.expected) < found.abs_diff(self.expected);
            if score >= best - 0.02 && nearer {
                found = shift;
            }
        }
        // Being close to the expected shift must not cost a row.
        for shift in found.saturating_sub(3).max(1)..=(found + 3).min(h - 1) {
            if scores[shift] > scores[found] {
                found = shift;
            }
        }
        if band.restricted && matches[found] < 20 {
            return 0;
        }
        let ambiguous = |s: usize| s.abs_diff(found) > 4 && 1.0 - scores[s] < 0.1 + 2.5 * (1.0 - best);
        if !exact && (1..h).any(ambiguous) {
            return 0;
        }
        found
    }

    fn clear_peak(&self, samples: &[usize], before_end: usize, scores: &[f64], matches: &[usize]) -> usize {
        let matching_rows = |shift: usize| {
            let offset = shift * self.w;
            let mut rows: Vec<usize> = samples
                .iter()
                .filter(|&&i| i + offset < before_end && self.fits(i, offset, true))
                .map(|i| i / self.w)
                .collect();
            rows.dedup();
            rows.len()
        };
        let most = matches.iter().copied().max().unwrap_or(0);
        let found = matches.iter().position(|&m| m == most).unwrap_or(0);
        let last = scores.len() - 1;
        if self.expected > 0 {
            // Sections that expand or collapse can create two shifts; prefer a strong one near the expected speed.
            let window = (self.expected / 8).max(6);
            let mut near = self.expected.min(last);
            for shift in self.expected.saturating_sub(window).max(1)..=(self.expected + window).min(last) {
                if matches[shift] > matches[near] {
                    near = shift;
                }
            }
            let mut sorted = matches.to_vec();
            let median = *sorted.select_nth_unstable(matches.len() / 2).1;
            if matches[near] >= MIN_CLEAR_MATCHES.max(5 * median)
                && matches[near] >= matches[found] / 3
                && scores[near] >= MIN_CLEAR_SCORE
                && matching_rows(near) >= MIN_CLEAR_ROWS
            {
                return near;
            }
        }
        // Smooth scrolling routinely varies the shift, so an unambiguous peak elsewhere is accepted too.
        if matches[found] < MIN_CLEAR_MATCHES || scores[found] < MIN_CLEAR_SCORE {
            return 0;
        }
        let competes = |s: usize| {
            s.abs_diff(found) > 3
                && (matches[s] > matches[found] / 2
                    || matches[s] >= (MIN_CLEAR_MATCHES / 3).max(12) && scores[s] > scores[found] / 2.0)
        };
        if (1..scores.len()).any(competes) || matching_rows(found) < MIN_CLEAR_ROWS {
            return 0;
        }
        found
    }

    /// Lets every row vote on its own. Rows of marquees and animated ads match nowhere and cast no vote, so they
    /// cannot drown out a single clean heading.
    fn match_rows(&self, end: usize, exact: bool) -> usize {
        let (w, h) = (self.w, self.h);
        let rows: Vec<(usize, Vec<usize>)> = self
            .changed
            .chunk_by(|a, b| a / w == b / w)
            .filter(|r| r.len() >= 3)
            .map(|r| (r[0] / w, r.iter().step_by((r.len() / 90).max(1)).copied().collect()))
            .collect();
        if rows.len() < 5 {
            return 0;
        }
        let votes: Vec<(usize, usize)> = (0..h)
            .into_par_iter()
            .with_min_len(16)
            .map(|shift| {
                let mut vote = (0, 0);
                for (_, samples) in rows.iter().take_while(|(y, _)| shift > 0 && (y + shift) * w < end) {
                    let hits = samples.iter().filter(|&&i| self.fits(i, shift * w, exact)).count();
                    if hits * 5 >= samples.len() * 4 {
                        vote = (vote.0 + hits, vote.1 + 1);
                    }
                }
                vote // (edges, rows)
            })
            .collect();
        let mut best = 0;
        for shift in 1..h {
            if votes[shift] > votes[best] {
                best = shift;
            }
        }
        if best == 0 || votes[best].1 < 5 || votes[best].0 < 24 {
            return 0;
        }
        let near = self.expected > 0 && best.abs_diff(self.expected) <= (self.expected / 6).max(10);
        let ratio = if near { 0.70 } else { 0.50 };
        let rival = |s: usize| {
            s.abs_diff(best) > 3
                && votes[s].0 as f64 > votes[best].0 as f64 * ratio
                && votes[s].1 as f64 > votes[best].1 as f64 * ratio
        };
        if (1..h).any(rival) {
            0
        } else {
            best
        }
    }
}
