//! Language choice and clean-up of recognized text. Recognition itself runs locally in Apple's Vision framework.

/// The remembered language if available, else Chinese or Japanese (which also read Latin letters), else the first.
pub fn choose_language<'a>(installed: &'a [String], saved: Option<&str>) -> Option<&'a str> {
    let starts = |prefix: &'static str| move |l: &&String| l.to_lowercase().starts_with(prefix);
    let remembered = saved.and_then(|s| installed.iter().find(|l| l.eq_ignore_ascii_case(s)));
    remembered
        .or_else(|| installed.iter().find(starts("zh")))
        .or_else(|| installed.iter().find(starts("ja")))
        .or_else(|| installed.first())
        .map(String::as_str)
}

/// Removes the spaces that recognition puts between CJK characters and around full-width punctuation.
pub fn clean_line(line: &str) -> String {
    let chars: Vec<char> = line.chars().collect();
    let extra = |i: usize| {
        if chars[i] != ' ' || i == 0 || i + 1 == chars.len() {
            return false;
        }
        let (before, after) = (chars[i - 1], chars[i + 1]);
        wide_punctuation(before) || wide_punctuation(after) || cjk(before) && cjk(after)
    };
    (0..chars.len()).filter(|&i| !extra(i)).map(|i| chars[i]).collect()
}

fn wide_punctuation(c: char) -> bool {
    matches!(c, '\u{3001}'..='\u{3003}' | '\u{3008}'..='\u{3011}' | '\u{FF01}'..='\u{FF0F}' | '\u{FF1A}'..='\u{FF20}')
}

fn cjk(c: char) -> bool {
    matches!(c, '\u{3005}'..='\u{30FF}' | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}' | '\u{F900}'..='\u{FAFF}')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn languages_and_spaces() {
        let list = |l: &[&str]| l.iter().map(ToString::to_string).collect::<Vec<_>>();
        let all = list(&["en-US", "zh-Hans", "fr-FR"]);
        assert_eq!(choose_language(&all, None), Some("zh-Hans"));
        assert_eq!(choose_language(&all, Some("fr-fr")), Some("fr-FR"));
        assert_eq!(choose_language(&list(&["en-US", "fr-FR"]), Some("xx")), Some("en-US"));
        assert_eq!(choose_language(&[], None), None);
        assert_eq!(clean_line("你 好 ， 世 界 ！"), "你好，世界！");
        assert_eq!(clean_line("Hello world 123"), "Hello world 123");
        assert_eq!(clean_line("MinimalAD 截 图 工 具"), "MinimalAD 截图工具");
    }
}
