//! Number formatting shared by all views.

/// `12.3MB/s`, used where there is room.
pub fn bytes_per_sec(value: f64) -> String {
    let (n, unit) = scale(value);
    match unit {
        0 => format!("{n:.0}B/s"),
        1 => format!("{n:.0}KB/s"),
        2 => format!("{n:.1}MB/s"),
        _ => format!("{n:.1}GB/s"),
    }
}

/// `12.3M`, for the menu bar.
pub fn compact_speed(value: f64) -> String {
    let (n, unit) = scale(value);
    match unit {
        0 => format!("{n:.0}B"),
        1 => format!("{n:.0}K"),
        2 => format!("{n:.1}M"),
        _ => format!("{n:.1}G"),
    }
}

fn scale(value: f64) -> (f64, u8) {
    let mut n = value.max(0.0);
    let mut unit = 0;
    while n >= 1024.0 && unit < 3 {
        n /= 1024.0;
        unit += 1;
    }
    (n, unit)
}

/// File sizes in decimal units, like Finder.
pub fn file_size(bytes: i64) -> String {
    let b = bytes.max(0) as f64;
    match b {
        b if b < 1e3 => format!("{b:.0} B"),
        b if b < 1e6 => format!("{:.0} KB", b / 1e3),
        b if b < 1e9 => format!("{:.1} MB", b / 1e6),
        b if b < 1e12 => format!("{:.2} GB", b / 1e9),
        b => format!("{:.2} TB", b / 1e12),
    }
}

/// `1,234,567`
pub fn grouped(n: i64) -> String {
    let digits = n.unsigned_abs().to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3 + 1);
    if n < 0 {
        out.push('-');
    }
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units() {
        assert_eq!(bytes_per_sec(512.0), "512B/s");
        assert_eq!(bytes_per_sec(2048.0), "2KB/s");
        assert_eq!(compact_speed(1.5 * 1024.0 * 1024.0), "1.5M");
        assert_eq!(file_size(1_500_000), "1.5 MB");
        assert_eq!(grouped(1_234_567), "1,234,567");
        assert_eq!(grouped(-12), "-12");
    }
}
