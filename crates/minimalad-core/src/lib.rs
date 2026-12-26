//! Platform-neutral building blocks shared by every MinimalAD module.
pub mod fmt;
pub mod geometry;
pub mod history;
pub mod hotkey;
pub mod i18n;
pub mod ring;
pub mod time;
pub mod version;

pub use geometry::{Edges, PixelRect};
pub use history::UndoHistory;
pub use hotkey::Hotkey;
pub use i18n::{Arg, Lang, K};
pub use ring::RingBuffer;
pub use version::Version;
