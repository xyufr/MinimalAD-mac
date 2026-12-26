//! Reads text that was drawn for the test, with the real recognition of macOS.
use minimalad_platform_macos::{ocr, picture::Picture};
use minimalad_renderer::{Bitmap, Color, Font, Rect, Weight};

fn page(lines: &[&str]) -> Picture {
    let b = Bitmap::draw(520.0, 40.0 * lines.len() as f64 + 20.0, 2.0, |p| {
        p.rect(Rect::new(0.0, 0.0, 600.0, 400.0), Color::rgb(0xFFFFFF));
        for (i, line) in lines.iter().enumerate() {
            let r = Rect::new(20.0, 10.0 + 40.0 * i as f64, 480.0, 40.0);
            p.text(line, r, Font::new(20.0, Weight::Regular), Color::rgb(0x111111), 0.0);
        }
    });
    Picture::new(b.width, b.height, b.pixels)
}

#[test]
fn reads_english_french_and_chinese() {
    let picture = page(&["Performance monitor", "Mémoire utilisée à midi", "系统性能监控与截图工具"]);
    let text = ocr::recognize(&picture, ocr::AUTO, &ocr::Cancel::default()).unwrap().unwrap();
    assert!(text.contains("Performance monitor"), "{text}");
    assert!(text.contains("系统性能监控与截图工具"), "{text}");
    let text = ocr::recognize(&picture, "fr-FR", &ocr::Cancel::default()).unwrap().unwrap();
    assert!(text.contains("Mémoire utilisée à midi"), "{text}");
}

#[test]
fn can_be_canceled() {
    let cancel = ocr::Cancel::default();
    cancel.cancel();
    assert!(ocr::recognize(&page(&["Text"]), ocr::AUTO, &cancel).is_none());
    let tags = ocr::languages();
    assert!(tags.iter().any(|(t, _)| t == "zh-Hans") && tags.iter().any(|(t, _)| t == "fr-FR"));
}
