//! Platform-neutral parts of screen recording: picture format, area, sound timing and pointer effects.
mod audio;
mod effects;
mod format;

pub use audio::{interleave, AudioTimeline};
pub use effects::{PointerEffects, LEFT_COLOR, LENS_GROW_TIME, LENS_TIME, RIGHT_COLOR, RING_TIME};
pub use format::{resize_area, VideoFormat, FRAME_RATE, MIN_SIZE};
