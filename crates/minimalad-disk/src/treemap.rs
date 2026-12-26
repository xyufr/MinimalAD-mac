//! Squarified treemap layout (Bruls, Huizing, van Wijk).

/// Lays out `weights` (sorted descending) in a rectangle and returns `[x, y, w, h]` for each.
pub fn layout(weights: &[f64], [mut x, mut y, mut w, mut h]: [f64; 4]) -> Vec<[f64; 4]> {
    let total: f64 = weights.iter().sum();
    let mut out = Vec::with_capacity(weights.len());
    if total <= 0.0 || w <= 0.0 || h <= 0.0 {
        return vec![[x, y, 0.0, 0.0]; weights.len()];
    }
    let scale = w * h / total;
    let mut rest = weights;
    while !rest.is_empty() {
        let side = w.min(h).max(1e-9);
        // Grow the row while the worst aspect ratio in it improves.
        let worst = |sum: f64, max: f64, min: f64| {
            let s2 = (sum * scale).powi(2);
            let side2 = side * side;
            (side2 * max * scale / s2).max(s2 / (side2 * min.max(1e-12) * scale))
        };
        let (mut count, mut sum) = (1, rest[0]);
        while let Some(&next) = rest.get(count) {
            if worst(sum + next, rest[0], next) > worst(sum, rest[0], rest[count - 1]) {
                break;
            }
            sum += next;
            count += 1;
        }
        let thickness = sum * scale / side;
        let mut along = 0.0;
        for &weight in &rest[..count] {
            let length = if sum > 0.0 { weight / sum * side } else { 0.0 };
            out.push(if w >= h { [x, y + along, thickness, length] } else { [x + along, y, length, thickness] });
            along += length;
        }
        if w >= h {
            x += thickness;
            w -= thickness;
        } else {
            y += thickness;
            h -= thickness;
        }
        rest = &rest[count..];
    }
    out
}

#[cfg(test)]
mod tests {
    #[test]
    fn fills_the_area_proportionally() {
        let weights = [6.0, 6.0, 4.0, 3.0, 2.0, 2.0, 1.0];
        let rects = super::layout(&weights, [0.0, 0.0, 600.0, 400.0]);
        for (r, w) in rects.iter().zip(weights) {
            assert!((r[2] * r[3] - w * 10_000.0).abs() < 1.0, "{r:?}");
            assert!(r[0] >= -0.01 && r[1] >= -0.01 && r[0] + r[2] <= 600.01 && r[1] + r[3] <= 400.01);
            assert!(r[2] / r[3] < 4.0 && r[3] / r[2] < 4.0, "{r:?}");
        }
        assert_eq!(super::layout(&[], [0.0; 4]).len(), 0);
        assert_eq!(super::layout(&[0.0], [0.0, 0.0, 5.0, 5.0]).len(), 1);
    }
}
