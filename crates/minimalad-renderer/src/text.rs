use objc2_app_kit::{NSFont, NSFontWeightBold, NSFontWeightMedium, NSFontWeightRegular, NSFontWeightSemibold};
use objc2_core_foundation::{CFAttributedString, CFBoolean, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_text::{
    kCTFontAttributeName, kCTForegroundColorFromContextAttributeName, CTFont, CTLine, CTLineTruncationType,
};
use std::{cell::RefCell, collections::HashMap, rc::Rc};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Weight {
    Regular,
    Medium,
    Semibold,
    Bold,
}

/// San Francisco in a size and weight. Sizes are kept in tenths of a point so that they can be a cache key.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct Font {
    tenths: u16,
    pub weight: Weight,
    /// Digits of equal width, so that changing numbers do not jump.
    pub digits: bool,
}

impl Font {
    pub fn new(size: f64, weight: Weight) -> Self {
        Self { tenths: (size * 10.0).round() as u16, weight, digits: false }
    }
    pub fn digits(self) -> Self {
        Self { digits: true, ..self }
    }
    pub fn size(self) -> f64 {
        f64::from(self.tenths) / 10.0
    }

    pub(crate) fn ns_weight(weight: Weight) -> f64 {
        // SAFETY: constants exported by AppKit.
        unsafe {
            match weight {
                Weight::Regular => NSFontWeightRegular,
                Weight::Medium => NSFontWeightMedium,
                Weight::Semibold => NSFontWeightSemibold,
                Weight::Bold => NSFontWeightBold,
            }
        }
    }

    fn ct(self) -> CFRetained<CTFont> {
        let weight = Self::ns_weight(self.weight);
        let font = if self.digits {
            NSFont::monospacedDigitSystemFontOfSize_weight(self.size(), weight)
        } else {
            NSFont::systemFontOfSize_weight(self.size(), weight)
        };
        // SAFETY: NSFont and CTFont are toll-free bridged.
        unsafe { (*objc2::rc::Retained::as_ptr(&font).cast::<CTFont>()).retain() }
    }
}

trait RetainCt {
    fn retain(&self) -> CFRetained<CTFont>;
}
impl RetainCt for CTFont {
    fn retain(&self) -> CFRetained<CTFont> {
        // SAFETY: `self` is a valid object, and retaining it makes the new reference ours.
        unsafe { CFRetained::retain(std::ptr::NonNull::from(self)) }
    }
}

pub(crate) struct Line {
    pub line: CFRetained<CTLine>,
    pub width: f64,
    pub ascent: f64,
    pub descent: f64,
}

/// Longest first use of a line wins nothing: the whole cache is dropped when it is full, which is simple and rare.
const CAPACITY: usize = 800;

#[derive(Default)]
struct Cache {
    fonts: HashMap<Font, CFRetained<CTFont>>,
    lines: HashMap<(Font, u32), HashMap<Box<str>, Rc<Line>>>,
    count: usize,
}

thread_local! {
    static CACHE: RefCell<Cache> = RefCell::default();
}

fn layout(font: &CTFont, text: &str) -> CFRetained<CTLine> {
    // SAFETY: the keys are constants of Core Text and the values have the types they ask for.
    unsafe {
        let keys: [&CFString; 2] = [kCTFontAttributeName, kCTForegroundColorFromContextAttributeName];
        let values: [&CFType; 2] = [font.as_ref(), CFBoolean::new(true).as_ref()];
        let attributes = CFDictionary::from_slices(&keys, &values);
        let string = CFString::from_str(text);
        let attributed = CFAttributedString::new(None, Some(&string), Some(attributes.as_opaque()))
            .expect("a string with valid attributes");
        CTLine::with_attributed_string(&attributed)
    }
}

/// `max` is the available width; longer text ends with an ellipsis.
pub(crate) fn line(font: Font, text: &str, max: f64) -> Rc<Line> {
    let limit = if max.is_finite() { max.max(0.0).ceil() as u32 } else { u32::MAX };
    CACHE.with_borrow_mut(|cache| {
        if let Some(line) = cache.lines.get(&(font, limit)).and_then(|m| m.get(text)) {
            return line.clone();
        }
        if cache.count >= CAPACITY {
            cache.lines.clear();
            cache.count = 0;
        }
        let ct = cache.fonts.entry(font).or_insert_with(|| font.ct()).clone();
        let mut line = layout(&ct, text);
        let measure = |line: &CTLine| {
            let (mut ascent, mut descent, mut leading) = (0.0, 0.0, 0.0);
            // SAFETY: the pointers are valid for the duration of the call.
            let width = unsafe { line.typographic_bounds(&mut ascent, &mut descent, &mut leading) };
            (width, ascent, descent)
        };
        let (mut width, mut ascent, mut descent) = measure(&line);
        if width > max {
            // SAFETY: both lines are valid; the call returns nothing when not even the token fits.
            let cut =
                unsafe { line.truncated_line(max.max(0.0), CTLineTruncationType::End, Some(&layout(&ct, "…"))) };
            line = cut.unwrap_or_else(|| layout(&ct, ""));
            width = measure(&line).0;
        }
        if text.is_empty() {
            (ascent, descent) = (font.size() * 0.95, font.size() * 0.24);
        }
        let line = Rc::new(Line { line, width, ascent, descent });
        cache.lines.entry((font, limit)).or_default().insert(text.into(), line.clone());
        cache.count += 1;
        line
    })
}

/// Drops cached lines and fonts, for when the last window closes.
pub fn clear() {
    CACHE.with_borrow_mut(|c| *c = Cache::default());
}
