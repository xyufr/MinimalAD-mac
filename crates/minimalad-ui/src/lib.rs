//! The design system: tokens, controls, charts, and the native view that shows them.
//!
//! A page is a function that draws into a [`Ui`] and registers what can be clicked, with a typed action for each.
//! The same function serves the window, the tests that render to a bitmap, the keyboard and VoiceOver.
mod canvas;
mod chart;
mod scrollbar;
pub mod theme;
mod widgets;

pub use canvas::{accessibility_children, Canvas, Control, Event, Scene};
pub use chart::{chart, Series};
pub use minimalad_renderer::{clear_caches, Bitmap, Color, Font, Painter, Rect, Weight};
pub use scrollbar::ScrollBar;
pub use theme::Tokens;
pub use widgets::{Button, Hit, Input, Role, Tone, Ui};
