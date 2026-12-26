use crate::{Color, Painter, Rect, Tokens};

pub struct Series<'a> {
    pub values: &'a [f32],
    pub color: Color,
    pub fill: bool,
}

/// Lines over a light grid. Values run from 0 to `max`; negative ones are gaps.
///
/// More values than pixels are reduced to the lowest and highest per pixel column, so short peaks stay visible and
/// the cost depends on the width of the chart, not on the length of the history.
pub fn chart(p: &Painter, t: &Tokens, r: Rect, series: &[Series], max: f32) {
    p.fill(r, 6.0, t.window);
    let inner = r.inset(4.0, 5.0);
    for i in 0..=2 {
        let y = inner.y + inner.h * f64::from(i) / 2.0;
        p.rect(Rect::new(inner.x, y - 0.25, inner.w, 0.5), t.border);
    }
    let max = if max > 0.0 { max } else { 1.0 };
    let y = |v: f32| inner.bottom() - inner.h * f64::from((v / max).clamp(0.0, 1.0));
    for s in series.iter().filter(|s| s.values.len() > 1) {
        let step = inner.w / (s.values.len() - 1) as f64;
        let columns = (inner.w.ceil() as usize).max(1);
        let mut points: Vec<(f64, f64)> = Vec::with_capacity(columns.min(s.values.len()) * 2);
        let flush = |points: &mut Vec<(f64, f64)>| {
            if let (Some(&first), Some(&last)) = (points.first(), points.last()) {
                if s.fill {
                    let corners = [(last.0, inner.bottom()), (first.0, inner.bottom())];
                    p.polygon(points.iter().copied().chain(corners), s.color.alpha(0.16));
                }
                p.polyline(points.iter().copied(), 1.4, s.color);
            }
            points.clear();
        };
        if s.values.len() <= columns * 2 {
            for (i, &v) in s.values.iter().enumerate() {
                if v < 0.0 {
                    flush(&mut points);
                } else {
                    points.push((inner.x + i as f64 * step, y(v)));
                }
            }
        } else {
            for column in 0..columns {
                let range = column * s.values.len() / columns..(column + 1) * s.values.len() / columns;
                let known = s.values[range].iter().copied().filter(|v| *v >= 0.0);
                let (low, high) = known.fold((f32::MAX, -1.0f32), |a, v| (a.0.min(v), a.1.max(v)));
                if high < 0.0 {
                    flush(&mut points);
                    continue;
                }
                let x = inner.x + column as f64 * inner.w / columns as f64;
                points.push((x, y(high)));
                if low < high {
                    points.push((x, y(low)));
                }
            }
        }
        flush(&mut points);
    }
}
