//! Mosaic and blur. Both keep one small picture that is enlarged when drawn, not a second full-size copy.
use rayon::prelude::*;

/// One pixel per block of the original. Blocks at the right and bottom edge may be cut.
#[derive(Clone, Debug, PartialEq)]
pub struct Small {
    pub width: usize,
    pub height: usize,
    /// Side of a block in pixels of the original.
    pub block: usize,
    pub pixels: Vec<u32>,
}

/// Block size for strength 0 (fine) to 2 (coarse).
pub fn block_size(strength: u8, scale: f64) -> usize {
    ((f64::from(6 << strength.min(2)) * scale).round() as usize).max(4)
}

/// Averages each block. `stride` is the distance between rows in pixels.
pub fn mosaic(pixels: &[u32], width: usize, height: usize, stride: usize, block: usize) -> Small {
    let (cols, rows) = (width.div_ceil(block), height.div_ceil(block));
    let mut out = vec![0u32; cols * rows];
    out.par_chunks_mut(cols.max(1)).enumerate().for_each(|(row, out)| {
        let mut sums = vec![[0u32; 3]; cols];
        let lines = row * block..((row + 1) * block).min(height);
        let count = lines.len() as u32;
        for y in lines {
            let line = &pixels[y * stride..y * stride + width];
            for (sum, block) in sums.iter_mut().zip(line.chunks(block)) {
                for p in block {
                    sum[0] += p >> 16 & 0xFF;
                    sum[1] += p >> 8 & 0xFF;
                    sum[2] += p & 0xFF;
                }
            }
        }
        for (i, (out, [r, g, b])) in out.iter_mut().zip(sums).enumerate() {
            let n = count * (width - i * block).min(block) as u32;
            *out = 0xFF00_0000 | ((r / n) << 16) | ((g / n) << 8) | (b / n);
        }
    });
    Small { width: cols, height: rows, block, pixels: out }
}

/// Smooths a mosaic with a 3x3 binomial kernel; enlarged with interpolation it is a soft blur.
pub fn soften(small: &Small) -> Small {
    let (w, h) = (small.width, small.height);
    let at = |x: usize, y: usize| small.pixels[y * w + x];
    let mut out = small.clone();
    for y in 0..h {
        let ys = [(y.saturating_sub(1), 1), (y, 2), ((y + 1).min(h - 1), 1)];
        for x in 0..w {
            let xs = [(x.saturating_sub(1), 1), (x, 2), ((x + 1).min(w - 1), 1)];
            let mut sum = [8u32; 3];
            for (sy, wy) in ys {
                for (sx, wx) in xs {
                    let p = at(sx, sy);
                    sum[0] += wx * wy * (p >> 16 & 0xFF);
                    sum[1] += wx * wy * (p >> 8 & 0xFF);
                    sum[2] += wx * wy * (p & 0xFF);
                }
            }
            out.pixels[y * w + x] = 0xFF00_0000 | ((sum[0] / 16) << 16) | ((sum[1] / 16) << 8) | (sum[2] / 16);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn averages_blocks_and_ignores_padding() {
        // 5x3 pixels in rows of 6; the padding is bright and must not leak in.
        let mut p = vec![0xFFFF_FFFFu32; 18];
        for y in 0..3 {
            for x in 0..5 {
                p[y * 6 + x] = 0xFF00_0000 | ((x as u32 * 10) << 16) | (y as u32 * 10);
            }
        }
        let m = mosaic(&p, 5, 3, 6, 4);
        assert_eq!((m.width, m.height), (2, 1));
        assert_eq!(m.pixels, [0xFF0F_000A, 0xFF28_000A]);
        let flat = Small { width: 3, height: 2, block: 4, pixels: vec![0xFF12_3456; 6] };
        assert_eq!(soften(&flat), flat, "an even area stays the same");
        assert_eq!([0, 1, 2].map(|s| block_size(s, 2.0)), [12, 24, 48]);
    }
}
