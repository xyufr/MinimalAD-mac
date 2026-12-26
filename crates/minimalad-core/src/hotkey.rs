//! Global shortcut definition using Carbon key codes and modifier bits (the format of the config file).
use serde::{Deserialize, Serialize};

pub const CMD: u32 = 1 << 8;
pub const SHIFT: u32 = 1 << 9;
pub const OPTION: u32 = 1 << 11;
pub const CONTROL: u32 = 1 << 12;
const RELEVANT: u32 = CMD | SHIFT | OPTION | CONTROL;

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
pub struct Hotkey {
    #[serde(rename = "keyCode")]
    pub key: u32,
    #[serde(rename = "carbonModifiers")]
    pub mods: u32,
}

const FUNCTION_KEYS: [(u32, &str); 20] = [
    (122, "F1"),
    (120, "F2"),
    (99, "F3"),
    (118, "F4"),
    (96, "F5"),
    (97, "F6"),
    (98, "F7"),
    (100, "F8"),
    (101, "F9"),
    (109, "F10"),
    (103, "F11"),
    (111, "F12"),
    (105, "F13"),
    (107, "F14"),
    (113, "F15"),
    (106, "F16"),
    (64, "F17"),
    (79, "F18"),
    (80, "F19"),
    (90, "F20"),
];

/// Key codes of A-Z then 0-9 on the ANSI layout.
const REGULAR_KEYS: [u32; 36] = [
    0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6, 29, 18, 19, 20, 21,
    23, 22, 26, 28, 25,
];

impl Hotkey {
    pub const SCREENSHOT: Self = Self { key: 0, mods: OPTION | CMD };
    pub const F1: Self = Self { key: 122, mods: 0 };
    pub const RECORDING: Self = Self { key: 15, mods: OPTION | CMD };
    pub const CTRL_F1: Self = Self { key: 122, mods: CONTROL };

    pub fn is_function_key(self) -> bool {
        FUNCTION_KEYS.iter().any(|(k, _)| *k == self.key)
    }

    /// Function keys work alone; letters and digits need Command, Option or Control.
    pub fn is_allowed(self) -> bool {
        self.is_function_key() || (REGULAR_KEYS.contains(&self.key) && self.mods & (CMD | OPTION | CONTROL) != 0)
    }

    pub fn matches(self, key: u32, mods: u32) -> bool {
        self.key == key && self.mods & RELEVANT == mods & RELEVANT
    }

    pub fn display(self) -> String {
        let mut out = String::new();
        for (bit, symbol) in [(CONTROL, '⌃'), (OPTION, '⌥'), (SHIFT, '⇧'), (CMD, '⌘')] {
            if self.mods & bit != 0 {
                out.push(symbol);
            }
        }
        if let Some((_, name)) = FUNCTION_KEYS.iter().find(|(k, _)| *k == self.key) {
            out.push_str(name);
        } else if let Some(i) = REGULAR_KEYS.iter().position(|k| *k == self.key) {
            out.push(if i < 26 { (b'A' + i as u8) as char } else { (b'0' + (i - 26) as u8) as char });
        } else {
            out.push_str(&format!("Key({})", self.key));
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validation_and_display() {
        assert!(Hotkey::SCREENSHOT.is_allowed());
        assert_eq!(Hotkey::SCREENSHOT.display(), "⌥⌘A");
        assert_eq!(Hotkey::RECORDING.display(), "⌥⌘R");
        assert_eq!(Hotkey::CTRL_F1.display(), "⌃F1");
        assert_eq!(Hotkey { key: 25, mods: CMD }.display(), "⌘9");
        assert!(Hotkey::F1.is_allowed());
        assert!(!Hotkey { key: 0, mods: 0 }.is_allowed());
        assert!(!Hotkey { key: 0, mods: SHIFT }.is_allowed());
        assert!(Hotkey::F1.matches(122, 0) && !Hotkey::F1.matches(122, CMD));
        assert!(Hotkey::SCREENSHOT.matches(0, OPTION | CMD) && !Hotkey::SCREENSHOT.matches(0, CMD));
    }
}
