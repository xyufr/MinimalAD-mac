//! Just enough calendar math for timestamps in logs, exports and file names.
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64())
}

fn civil(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}

fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let doy = (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + day - 1;
    era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
}

/// `2026-01-02T03:04:05Z`, or with milliseconds.
pub fn iso8601(timestamp: f64, millis: bool) -> String {
    let total_ms = (timestamp * 1000.0).round() as i64;
    let (secs, ms) = (total_ms.div_euclid(1000), total_ms.rem_euclid(1000));
    let (y, m, d) = civil(secs.div_euclid(86_400));
    let s = secs.rem_euclid(86_400);
    let (h, min, sec) = (s / 3600, s / 60 % 60, s % 60);
    if millis {
        format!("{y:04}-{m:02}-{d:02}T{h:02}:{min:02}:{sec:02}.{ms:03}Z")
    } else {
        format!("{y:04}-{m:02}-{d:02}T{h:02}:{min:02}:{sec:02}Z")
    }
}

pub fn parse_iso8601(text: &str) -> Option<f64> {
    let field = |a: usize, b: usize| text.get(a..b)?.parse::<i64>().ok();
    let days = days_from_civil(field(0, 4)?, field(5, 7)?, field(8, 10)?);
    Some((days * 86_400 + field(11, 13)? * 3600 + field(14, 16)? * 60 + field(17, 19)?) as f64)
}

fn local(timestamp: f64) -> libc::tm {
    let secs = timestamp as libc::time_t;
    // SAFETY: `tm` is plain old data, and `localtime_r` only writes to the struct it is given.
    unsafe {
        let mut tm = std::mem::zeroed();
        libc::localtime_r(&secs, &mut tm);
        tm
    }
}

pub fn local_hms(timestamp: f64) -> String {
    let t = local(timestamp);
    format!("{:02}:{:02}:{:02}", t.tm_hour, t.tm_min, t.tm_sec)
}

pub fn local_date_time(timestamp: f64) -> String {
    let t = local(timestamp);
    format!("{:04}-{:02}-{:02} {:02}:{:02}", t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min)
}

/// `20260102_030405`, for file names.
pub fn local_stamp(timestamp: f64) -> String {
    let t = local(timestamp);
    format!("{:04}{:02}{:02}_{:02}{:02}{:02}", t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso_round_trip() {
        assert_eq!(iso8601(0.0, false), "1970-01-01T00:00:00Z");
        assert_eq!(iso8601(1_709_209_845.25, true), "2024-02-29T12:30:45.250Z");
        for t in [0.0, 1_709_209_845.0, 1_798_000_000.0] {
            assert_eq!(parse_iso8601(&iso8601(t, false)), Some(t));
        }
        assert_eq!(parse_iso8601("garbage"), None);
    }
}
