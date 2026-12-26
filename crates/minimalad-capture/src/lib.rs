//! Platform-neutral capture logic: joining the frames of a scrolling area into one tall picture.
mod matching;
pub mod scroll;
mod stitch;

pub use stitch::{Mismatch, Step, Stitcher};
