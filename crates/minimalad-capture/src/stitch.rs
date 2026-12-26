use crate::matching::{same, Frames, COLOR, EDGE, MIN_SAMPLES};
use flate2::{read::ZlibDecoder, write::ZlibEncoder, Compression};
use std::io::{Read, Write};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Step {
    /// The content moved up and the new part was appended.
    Added,
    Unchanged,
    /// The picture changed, but does not overlap the previous one.
    NoOverlap,
    /// Only an inner area scrolled, such as a code box. Nothing was added.
    Partial,
}

/// Why a frame does not continue the joined picture.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mismatch {
    /// Scrolled too far in either direction, or something else is shown.
    Unknown,
    /// The content is slightly above the end of the joined picture.
    ScrolledUp,
    /// Nothing scrolled, but part of the content changed: a menu, an animation, a late image.
    ContentChanged,
}

enum Pixels {
    Raw(Vec<u32>),
    Packed(Vec<u8>),
}

struct Part {
    start: usize,
    rows: usize,
    pixels: Pixels,
}

const CELLS: usize = 8;
const MIN_SAME_CELLS: f64 = 0.6;

/// Joins frames of a scrolling area into one tall picture. Pixels are 32-bit with color in the lower 24 bits.
///
/// Copes with fixed headers and footers, sidebars, floating banners, translucent overlays and sub-pixel scrolling.
/// Parts further than two frames from the end are compressed, so memory stays bounded by the content, not the height.
pub struct Stitcher {
    pub width: usize,
    pub frame_height: usize,
    pub height: usize,
    pub last_shift: usize,
    /// Share of the content that did not move with the last shift.
    pub last_still: f64,
    parts: Vec<Part>,
    packed: usize,
    cache: Option<(usize, Vec<u32>)>,
    /// Unchanged rows at the top and bottom in all frames so far.
    fixed: Option<(usize, usize)>,
    previous: Vec<u32>,
    /// Rows of `previous` above this are not in the joined picture; older frames show them better.
    seam: usize,
    /// Same position as `previous` but with changed content. Never part of the result.
    changed: Option<Vec<u32>>,
}

impl Stitcher {
    pub fn new(width: usize, height: usize, first: &[u32]) -> Self {
        assert!(width > 0 && height > 1 && first.len() == width * height);
        let mut s = Self {
            width,
            frame_height: height,
            height: 0,
            last_shift: 0,
            last_still: 0.0,
            parts: Vec::new(),
            packed: 0,
            cache: None,
            fixed: None,
            previous: first.to_vec(),
            seam: 0,
            changed: None,
        };
        s.append(first);
        s
    }

    /// Bytes held for the joined picture and the frames needed to continue it.
    pub fn memory(&self) -> usize {
        let part = |p: &Part| match &p.pixels {
            Pixels::Raw(v) => v.capacity() * 4,
            Pixels::Packed(v) => v.capacity(),
        };
        let extra = self.changed.as_ref().map_or(0, Vec::capacity) + self.cache.as_ref().map_or(0, |c| c.1.capacity());
        self.parts.iter().map(part).sum::<usize>() + (self.previous.capacity() + extra) * 4
    }

    pub fn add(&mut self, frame: &[u32], expected: usize, max_still: f64) -> Step {
        assert_eq!(frame.len(), self.previous.len());
        let mut previous = std::mem::take(&mut self.previous);
        let mut step = self.add_after(&previous, frame, expected, max_still);
        if step == Step::NoOverlap {
            if let Some(changed) = self.changed.take() {
                step = self.add_after(&changed, frame, expected, max_still);
                self.changed = Some(changed);
            }
        }
        if step == Step::Added {
            previous.copy_from_slice(frame);
            self.changed = None;
        }
        self.previous = previous;
        step
    }

    /// Explains `NoOverlap`. After `ContentChanged`, later frames can also continue from `frame`.
    pub fn explain(&mut self, frame: &[u32], max_still: f64) -> Mismatch {
        assert_eq!(frame.len(), self.previous.len());
        let limit = max_still.max(MIN_SAME_CELLS);
        let alike = |before: &[u32]| self.same_cells(before, frame) > limit;
        if alike(&self.previous) || self.changed.as_deref().is_some_and(alike) {
            self.changed = Some(frame.to_vec());
            return Mismatch::ContentChanged;
        }
        // Seen backwards, scrolling up is scrolling down.
        let footer = self.unchanged_rows(&self.previous, frame, false);
        match self.find_shift(frame, &self.previous, footer, 0).0 {
            Step::Added => Mismatch::ScrolledUp,
            _ => Mismatch::Unknown,
        }
    }

    /// Continues with another frame height after the lower edge of the area was dragged.
    pub fn resize(&mut self, frame: &[u32], height: usize) {
        assert!(height > 1 && frame.len() == self.width * height);
        self.fixed = None;
        let seam = self.frame_height.min(height) / 2;
        self.remove_bottom(self.frame_height - seam);
        self.frame_height = height;
        self.append(&frame[seam * self.width..]);
        self.previous = frame.to_vec();
        self.seam = seam;
        self.changed = None;
    }

    /// Copies whole rows of the joined picture. `target` holds a multiple of `width` pixels.
    pub fn copy_rows(&mut self, first: usize, target: &mut [u32]) {
        let w = self.width;
        assert!(target.len().is_multiple_of(w) && first + target.len() / w <= self.height);
        let mut index = self.parts.partition_point(|p| p.start <= first).saturating_sub(1);
        let mut row = first;
        let mut rest = target;
        while !rest.is_empty() {
            let part = &self.parts[index];
            let skip = row - part.start;
            let count = (part.rows - skip).min(rest.len() / w);
            let (now, later) = rest.split_at_mut(count * w);
            let source = match &part.pixels {
                Pixels::Raw(v) => v,
                Pixels::Packed(data) => {
                    if self.cache.as_ref().is_none_or(|c| c.0 != index) {
                        self.cache = Some((index, unpack(data, part.rows * w)));
                    }
                    &self.cache.as_ref().unwrap().1
                }
            };
            now.copy_from_slice(&source[skip * w..(skip + count) * w]);
            rest = later;
            row += count;
            index += 1;
        }
    }

    /// Frees the frames that are only needed to continue.
    pub fn finish(&mut self) {
        self.previous = Vec::new();
        self.changed = None;
    }

    fn append(&mut self, pixels: &[u32]) {
        let rows = pixels.len() / self.width;
        self.parts.push(Part { start: self.height, rows, pixels: Pixels::Raw(pixels.to_vec()) });
        self.height += rows;
        while let Some(part) = self.parts.get_mut(self.packed) {
            if part.start + part.rows + 2 * self.frame_height > self.height {
                break;
            }
            if let Pixels::Raw(raw) = &part.pixels {
                part.pixels = Pixels::Packed(pack(raw));
            }
            self.packed += 1;
        }
    }

    fn remove_bottom(&mut self, rows: usize) {
        self.height -= rows;
        self.cache = None;
        while self.parts.last().is_some_and(|p| p.start >= self.height) {
            self.parts.pop();
        }
        if let Some(last) = self.parts.last_mut() {
            last.rows = last.rows.min(self.height - last.start);
            if let Pixels::Raw(v) = &mut last.pixels {
                v.truncate(last.rows * self.width);
            }
        }
        self.packed = self.packed.min(self.parts.len());
    }

    fn add_after(&mut self, before: &[u32], frame: &[u32], expected: usize, max_still: f64) -> Step {
        let footer = self.unchanged_rows(before, frame, false);
        let header = self.unchanged_rows(before, frame, true);
        let (step, shift, still) = self.find_shift(before, frame, footer, expected);
        if step != Step::Added {
            return step;
        }
        self.last_still = still;
        if still > max_still {
            return Step::Partial;
        }
        self.fixed = Some(self.fixed.map_or((header, footer), |f| (f.0.min(header), f.1.min(footer))));
        let overlap = self.frame_height - shift;
        let last = overlap - footer.min(overlap);
        let seam = self.find_seam(before, frame, shift, header.min(last), last);
        self.seam = seam;
        self.remove_bottom(overlap - seam);
        self.append(&frame[seam * self.width..]);
        self.last_shift = shift;
        Step::Added
    }

    /// Middle of the largest band that matches in both frames, away from floating banners and translucent headers.
    fn find_seam(&self, before: &[u32], after: &[u32], shift: usize, first: usize, last: usize) -> usize {
        if last <= first {
            return first;
        }
        let w = self.width;
        // How strongly a pixel looks like part of an overlay that stays in place.
        let overlay = |i: usize| {
            if i < w || !same(before[i], after[i], COLOR) || !same(before[i - w], after[i - w], COLOR) {
                0
            } else if same(after[i], after[i - w], EDGE) {
                1
            } else {
                4
            }
        };
        let rows: Vec<(usize, i64, i64)> = (first..last)
            .map(|y| {
                let (mut different, mut banner, mut header) = (0, 0, 0);
                for (i, &pixel) in after.iter().enumerate().take((y + 1) * w).skip(y * w) {
                    let source = i + shift * w;
                    if same(before[source], pixel, COLOR) {
                        continue;
                    }
                    different += 1;
                    if y + shift >= self.seam {
                        banner += overlay(source);
                    }
                    header += overlay(i);
                }
                (different, banner, header)
            })
            .collect();
        // Overlay pixels that stay in the result for a seam at each row.
        let mut kept = vec![rows.iter().map(|r| r.2).sum::<i64>()];
        for r in &rows {
            kept.push(kept[kept.len() - 1] + r.1 - r.2);
        }
        let least = kept.iter().copied().min().unwrap_or(0);
        let mut sorted: Vec<usize> = rows.iter().map(|r| r.0).collect();
        sorted.sort_unstable();
        let allowed = sorted[sorted.len() / 10] + w / 50;
        let (mut best, mut start) = ((0, 0), 0);
        for i in 0..=rows.len() {
            if i < rows.len() && rows[i].0 <= allowed && kept[i] <= least + (w / 50) as i64 {
                continue;
            }
            if i - start > best.1 {
                best = (start, i - start);
            }
            start = i + 1;
        }
        if best.1 > 0 {
            return first + best.0 + best.1 / 2;
        }
        first + kept.iter().position(|&k| k == least).unwrap_or(0)
    }

    fn find_shift(&self, before: &[u32], after: &[u32], footer: usize, expected: usize) -> (Step, usize, f64) {
        let (w, h) = (self.width, self.frame_height);
        let step = (w / 400).max(1);
        let (mut changed, mut still) = (Vec::new(), Vec::new());
        for y in 1..h {
            for i in (y * w + y % step..(y + 1) * w).step_by(step) {
                if same(after[i], after[i - w], EDGE) {
                    continue;
                }
                if same(before[i], after[i], COLOR) && same(before[i - w], after[i - w], COLOR) {
                    still.push(i);
                } else {
                    changed.push(i);
                }
            }
        }
        let shift = Frames { before, after, w, h, changed: &changed, expected }.find(footer);
        if shift > 0 {
            return (Step::Added, shift, self.still_part(before, after, &changed, &still, shift));
        }
        let edges = changed.len() + still.len();
        let unchanged = changed.len() < MIN_SAMPLES || (changed.len() as f64) < edges as f64 * 0.05;
        (if unchanged { Step::Unchanged } else { Step::NoOverlap }, 0, 0.0)
    }

    fn still_part(&self, before: &[u32], after: &[u32], changed: &[usize], still: &[usize], shift: usize) -> f64 {
        let (w, offset) = (self.width, shift * self.width);
        let (top, bottom) = self.fixed.unwrap_or_default();
        let inside = top * w..(self.frame_height - bottom.max(shift)) * w;
        let moved = changed.iter().filter(|i| inside.contains(i)).count();
        let fits =
            |i: usize| same(before[i + offset], after[i], COLOR) && same(before[i + offset - w], after[i - w], COLOR);
        let stayed = still.iter().filter(|&&i| inside.contains(&i) && !fits(i)).count();
        stayed as f64 / (moved + stayed).max(1) as f64
    }

    /// Rows that look the same in both frames, counted from the top or from the bottom.
    fn unchanged_rows(&self, before: &[u32], after: &[u32], from_top: bool) -> usize {
        let (w, h) = (self.width, self.frame_height);
        let equal = |rows: &usize| {
            let start = if from_top { *rows } else { h - 1 - rows } * w;
            let pairs = before[start..start + w].iter().zip(&after[start..start + w]);
            pairs.map(|(a, b)| u32::from(!same(*a, *b, COLOR))).sum::<u32>() as usize <= w / 50
        };
        (0..h).take_while(equal).count()
    }

    /// Share of the cells with content that look identical in both frames.
    fn same_cells(&self, before: &[u32], after: &[u32]) -> f64 {
        let w = self.width;
        let (top, bottom) = self.fixed.unwrap_or_default();
        let rows = (self.frame_height - bottom).saturating_sub(top);
        let (mut content, mut differs) = ([false; CELLS * CELLS], [false; CELLS * CELLS]);
        for y in 1..rows {
            for x in 0..w {
                let i = (top + y) * w + x;
                let cell = y * CELLS / rows * CELLS + x * CELLS / w;
                content[cell] |= !same(after[i], after[i - w], EDGE);
                differs[cell] |= !same(before[i], after[i], COLOR);
            }
        }
        let count = |f: fn(bool, bool) -> bool| content.iter().zip(&differs).filter(|(c, d)| f(**c, **d)).count();
        count(|c, d| c && !d) as f64 / count(|c, d| c || d).max(1) as f64
    }
}

fn pack(pixels: &[u32]) -> Vec<u8> {
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
    let mut bytes = Vec::with_capacity(1 << 16);
    for chunk in pixels.chunks(1 << 14) {
        bytes.clear();
        bytes.extend(chunk.iter().flat_map(|p| p.to_le_bytes()));
        encoder.write_all(&bytes).expect("writing to memory");
    }
    let mut packed = encoder.finish().expect("writing to memory");
    packed.shrink_to_fit();
    packed
}

fn unpack(data: &[u8], pixels: usize) -> Vec<u32> {
    let mut decoder = ZlibDecoder::new(data);
    let mut out = Vec::with_capacity(pixels);
    let mut bytes = vec![0; 1 << 16];
    while out.len() < pixels {
        let want = ((pixels - out.len()) * 4).min(bytes.len());
        decoder.read_exact(&mut bytes[..want]).expect("data packed by this module");
        out.extend(bytes[..want].as_chunks().0.iter().map(|c| u32::from_le_bytes(*c)));
    }
    out
}
