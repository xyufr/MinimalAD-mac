/// Keeps the sound in step with the picture. The system can pause delivery while nothing plays, so gaps are filled
/// with silence. Positions are counted in audio frames (one sample per channel).
#[derive(Default, Debug)]
pub struct AudioTimeline {
    /// End of what has been written.
    pub position: i64,
}

impl AudioTimeline {
    pub const SAMPLE_RATE: i64 = 48_000;
    pub const CHANNELS: usize = 2;
    /// Smaller differences are inaccurate timestamps; correcting them would be audible as clicks.
    const TOLERANCE: i64 = Self::SAMPLE_RATE * 40 / 1000;
    /// Sound arrives a little late. Silence is only certain after this time.
    const MAX_DELAY: i64 = Self::SAMPLE_RATE / 5;

    pub fn frames(seconds: f64) -> i64 {
        (seconds * Self::SAMPLE_RATE as f64) as i64
    }

    /// Places a packet that was played at `start`: first write `.0` frames of silence, then the packet without its
    /// first `.1` frames.
    pub fn add(&mut self, start: i64, frames: i64) -> (i64, i64) {
        let difference = start - self.position;
        let silence = if difference > Self::TOLERANCE { difference } else { 0 };
        let skip = if difference < -Self::TOLERANCE { (-difference).min(frames) } else { 0 };
        self.position += silence + frames - skip;
        (silence, skip)
    }

    /// Silence to write when no sound has arrived until `now`.
    pub fn fill_gap(&mut self, now: i64) -> i64 {
        if now - self.position > Self::MAX_DELAY + Self::TOLERANCE {
            self.fill_to(now - Self::MAX_DELAY)
        } else {
            0
        }
    }

    /// Silence to write so that the sound ends together with the picture.
    pub fn fill_to(&mut self, end: i64) -> i64 {
        let silence = (end - self.position).max(0);
        self.position += silence;
        silence
    }
}

/// Joins two channels into the 16-bit samples that the encoder takes.
pub fn interleave(left: &[f32], right: &[f32]) -> Vec<i16> {
    let sample = |v: &f32| (v.clamp(-1.0, 1.0) * 32767.0) as i16;
    left.iter().zip(right).flat_map(|(l, r)| [sample(l), sample(r)]).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn joins_fills_and_drops() {
        let mut t = AudioTimeline::default();
        for start in [0, 500, 940] {
            assert_eq!(t.add(start, 480), (0, 0));
        }
        assert_eq!(t.position, 1440);

        let mut t = AudioTimeline::default();
        assert_eq!(t.add(48_000, 480), (48_000, 0));
        assert_eq!(t.add(48_480 - 4800, 9600), (0, 4800));
        assert_eq!(t.add(-48_000, 480), (0, 480));
        assert_eq!(t.position, 48_480 + 4800);

        let mut t = AudioTimeline::default();
        assert_eq!((t.fill_gap(9600), t.fill_gap(48_000)), (0, 38_400));
        assert_eq!(t.add(38_400, 480), (0, 0));
        assert_eq!((t.fill_to(48_000), t.fill_to(100)), (48_000 - 38_880, 0));
    }
}
