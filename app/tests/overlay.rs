//! Draws the screenshot overlay offscreen in several states, on a drawn page instead of the user's screen.
use minimalad_app::views::{annotate::Backdrop, overlay};
use minimalad_config::ToolChoices;
use minimalad_core::Lang;
use minimalad_image_editor::{
    editor::{Command, Editor, LineKind, Redaction, Tool},
    encode,
};
use minimalad_platform_macos::picture::Picture;
use minimalad_ui::{Bitmap, Color, Font, Input, Rect, Weight};
use std::path::PathBuf;

const SIZE: (f64, f64) = (900.0, 560.0);

fn page() -> Backdrop {
    let b = Bitmap::draw(SIZE.0, SIZE.1, 2.0, |p| {
        p.rect(Rect::new(0.0, 0.0, SIZE.0, SIZE.1), Color::rgb(0xF7F9FC));
        for i in 0..18 {
            let line = format!("{i}. The quick brown fox jumps over the lazy dog 系统性能监控 0123456789");
            let r = Rect::new(40.0, 20.0 + 28.0 * f64::from(i), 820.0, 28.0);
            p.text(&line, r, Font::new(16.0, Weight::Regular), Color::rgb(0x1E293B), 0.0);
        }
    });
    Backdrop::new(Picture::new(b.width, b.height, b.pixels), 2.0)
}

fn save(name: &str, e: &Editor, back: &Backdrop, input: Input) {
    let mut hits = Vec::new();
    let b = Bitmap::draw(SIZE.0, SIZE.1, 1.0, |p| {
        p.image(&back.image, Rect::new(0.0, 0.0, SIZE.0, SIZE.1));
        hits = overlay::draw(p, e, back, Lang::En, input);
    });
    for (i, a) in hits.iter().enumerate() {
        assert!(hits[..i].iter().all(|b| !a.rect.intersects(b.rect)), "{name}: {:?}", a.label);
        assert!(a.rect.x >= 0.0 && a.rect.right() <= SIZE.0 && a.rect.bottom() <= SIZE.1, "{name}: {:?}", a.label);
    }
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../target/ui");
    std::fs::create_dir_all(&dir).unwrap();
    let mut out = Vec::new();
    let mut rows = |y: usize, row: &mut [u32]| row.copy_from_slice(&b.pixels[y * b.width..(y + 1) * b.width]);
    encode::png(&mut out, b.width, b.height, 72.0, &mut rows).unwrap();
    std::fs::write(dir.join(format!("overlay-{name}.png")), out).unwrap();
}

fn stroke(e: &mut Editor, points: &[(f64, f64)]) {
    e.down(points[0], 1, false);
    points[1..].iter().for_each(|p| e.drag(*p, false));
    e.up();
}

#[test]
fn overlay_in_all_states() {
    let back = page();
    let mut e = Editor::new(900, 560, ToolChoices::default(), None);
    save("start", &e, &back, Input::default());
    stroke(&mut e, &[(60.0, 60.0), (820.0, 440.0)]);
    e.command(Command::Tool(Tool::Mosaic));
    for (i, mode) in
        [Redaction::Rectangle, Redaction::Blur, Redaction::Blackout, Redaction::Ellipse, Redaction::SolidRectangle]
            .into_iter()
            .enumerate()
    {
        e.command(Command::Redaction(mode));
        let y = 75.0 + 56.0 * i as f64;
        stroke(&mut e, &[(80.0, y), (260.0, y + 40.0)]);
    }
    e.command(Command::Tool(Tool::Marker));
    stroke(&mut e, &[(300.0, 90.0), (560.0, 90.0)]);
    e.command(Command::Tool(Tool::Shape));
    stroke(&mut e, &[(300.0, 120.0), (500.0, 180.0)]);
    e.command(Command::Ellipse(true));
    stroke(&mut e, &[(520.0, 120.0), (700.0, 180.0)]);
    e.command(Command::Tool(Tool::Line));
    e.command(Command::Color(4));
    stroke(&mut e, &[(320.0, 300.0), (520.0, 220.0)]);
    e.command(Command::Line(LineKind::Straight));
    stroke(&mut e, &[(540.0, 300.0), (700.0, 220.0)]);
    e.add_text("标注 Text", (320.0, 340.0), 40.0, 0xF5222D);
    e.command(Command::Tool(Tool::Mosaic));
    let (bar, options) = overlay::bars(&e);
    let inside = |r: Option<Rect>| r.map(|r| (r.x + 120.0, r.y + 16.0));
    save("tools", &e, &back, Input { pointer: inside(bar), ..Default::default() });
    save("options", &e, &back, Input { pointer: inside(options), ..Default::default() });
    e.command(Command::Tool(Tool::ColorPicker));
    e.hover((400.0, 100.0), false);
    save("picker", &e, &back, Input::default());
    // A selection of the whole screen keeps its toolbar on it.
    let mut e = Editor::new(900, 560, ToolChoices::default(), Some(minimalad_core::PixelRect::new(0, 0, 900, 560)));
    e.command(Command::Tool(Tool::Pencil));
    save("full", &e, &back, Input::default());
}

#[test]
fn recording_windows() {
    use minimalad_app::recording::{draw_bar, draw_chooser, draw_editor, BarState, BAR};
    use minimalad_config::MouseEffect;
    use minimalad_core::PixelRect;
    use minimalad_platform_macos::capture::Screen;
    use minimalad_ui::{theme, Ui};
    let all = Rect::new(0.0, 0.0, SIZE.0, SIZE.1);
    let ready = BarState {
        started: false,
        paused: false,
        stopping: false,
        canceled: false,
        sound: true,
        muted: false,
        effect: MouseEffect::Colors,
        seconds: 0,
    };
    let running = BarState { started: true, seconds: 3725, effect: MouseEffect::Lens, ..ready.clone() };
    let saving = BarState { stopping: true, ..running.clone() };
    let b = Bitmap::draw(SIZE.0, SIZE.1, 1.0, |p| {
        p.rect(all, Color::rgb(0x8899AA));
        let screen = Screen { id: 0, width: SIZE.0, height: SIZE.1, scale: 2.0 };
        draw_editor(p, PixelRect::new(80, 100, 800, 500), screen, true);
        let mut y = 330.0;
        for state in [&ready, &running, &saving] {
            for (i, lang) in [Lang::Fr, Lang::Zh].into_iter().enumerate() {
                p.moved(10.0 + i as f64 * 330.0, y, || {
                    let mut ui = Ui::new(p, &theme::DARK, Input::default(), all);
                    draw_bar(&mut ui, BAR, state, lang);
                    let mut left = f64::MAX;
                    for h in &ui.hits {
                        assert!(h.rect.right() <= left, "buttons overlap");
                        left = h.rect.x;
                    }
                    assert!(left > 110.0, "no room for the time in {lang:?}: {left}");
                });
            }
            y += 60.0;
        }
        p.clipped(Rect::new(480.0, 0.0, 420.0, 300.0), 0.0, || {
            draw_chooser(p, all, Some(Rect::new(560.0, 100.0, 200.0, 120.0)), 2.0, Some("Drag"));
        });
    });
    let mut out = Vec::new();
    let mut rows = |y: usize, row: &mut [u32]| row.copy_from_slice(&b.pixels[y * b.width..(y + 1) * b.width]);
    encode::png(&mut out, b.width, b.height, 72.0, &mut rows).unwrap();
    std::fs::write(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../target/ui/recording.png"), out).unwrap();
}
