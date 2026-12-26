//! Draws the app icon in all sizes, and the background of the disk image: `artwork <folder>`.
//! `scripts/package.sh` turns the results into AppIcon.icns and the DMG.
use minimalad_image_editor::encode;
use minimalad_ui::{Bitmap, Color, Font, Painter, Rect, Weight};
use objc2_core_foundation::{CFRetained, CGFloat, CGPoint, CGSize};
use objc2_core_graphics::*;
use std::{fs, io::BufWriter, path::Path};

type Points = [(f64, f64)];

fn gradient(p: &Painter, stops: &[(f64, Color)], from: (f64, f64), to: (f64, f64)) {
    let parts: Vec<CGFloat> = stops.iter().flat_map(|s| s.1.parts()).collect();
    let places: Vec<CGFloat> = stops.iter().map(|s| s.0).collect();
    let space = CGColorSpace::new_device_rgb();
    // SAFETY: both arrays hold as many values as the number of stops says.
    let g = unsafe {
        CGGradient::with_color_components(space.as_deref(), parts.as_ptr(), places.as_ptr(), stops.len()).unwrap()
    };
    let point = |(x, y)| CGPoint { x, y };
    let options = CGGradientDrawingOptions::DrawsBeforeStartLocation | CGGradientDrawingOptions::DrawsAfterEndLocation;
    CGContext::draw_linear_gradient(Some(p.context()), Some(&g), point(from), point(to), options);
}

fn glow(p: &Painter, blur: f64, color: Color, dy: f64, draw: impl FnOnce()) {
    let ctx = Some(p.context());
    CGContext::save_g_state(ctx);
    let [r, g, b, a] = color.parts();
    let color = CGColor::new_srgb(r, g, b, a);
    CGContext::set_shadow_with_color(ctx, CGSize { width: 0.0, height: -dy }, blur, Some(&color));
    draw();
    CGContext::restore_g_state(ctx);
}

/// Apple's icon shape: a square whose corners have continuous curvature.
fn tile(r: Rect) -> CFRetained<CGMutablePath> {
    let path = CGMutablePath::new();
    let (n, half) = (5.0f64, r.w / 2.0);
    let (cx, cy) = (r.x + half, r.y + half);
    for i in 0..=720 {
        let a = f64::from(i) / 720.0 * std::f64::consts::TAU;
        let at = |v: f64| v.signum() * v.abs().powf(2.0 / n) * half;
        let (x, y) = (cx + at(a.cos()), cy + at(a.sin()));
        // SAFETY: a null transform means none.
        unsafe {
            if i == 0 {
                CGMutablePath::move_to_point(Some(&path), std::ptr::null(), x, y);
            } else {
                CGMutablePath::add_line_to_point(Some(&path), std::ptr::null(), x, y);
            }
        }
    }
    path
}

fn fill_path(p: &Painter, path: &CGPath, color: Color) {
    let [r, g, b, a] = color.parts();
    CGContext::set_rgb_fill_color(Some(p.context()), r, g, b, a);
    CGContext::add_path(Some(p.context()), Some(path));
    CGContext::fill_path(Some(p.context()));
}

/// A smooth curve through all points.
fn curve(points: &Points) -> Vec<(f64, f64)> {
    let mut out = Vec::new();
    for i in 0..points.len() - 1 {
        let at = |k: isize| points[(i as isize + k).clamp(0, points.len() as isize - 1) as usize];
        let (a, b, c, d) = (at(-1), at(0), at(1), at(2));
        for s in 0..24 {
            let t = f64::from(s) / 24.0;
            let mix = |a: f64, b: f64, c: f64, d: f64| {
                0.5 * (2.0 * b
                    + (c - a) * t
                    + (2.0 * a - 5.0 * b + 4.0 * c - d) * t * t
                    + (3.0 * b - a - 3.0 * c + d) * t * t * t)
            };
            out.push((mix(a.0, b.0, c.0, d.0), mix(a.1, b.1, c.1, d.1)));
        }
    }
    out.push(points[points.len() - 1]);
    out
}

/// Drawn on a canvas of 1024 points.
fn icon(p: &Painter, small: bool) {
    let r = Rect::new(100.0, 100.0, 824.0, 824.0);
    let shape = tile(r);
    glow(p, 26.0, Color::rgb(0x000000).alpha(0.35), 12.0, || fill_path(p, &shape, Color::rgb(0x0B1A33)));
    let ctx = Some(p.context());
    CGContext::save_g_state(ctx);
    CGContext::add_path(ctx, Some(&shape));
    CGContext::clip(ctx);
    let night = [(0.0, Color::rgb(0x1D4ED8)), (0.45, Color::rgb(0x12306E)), (1.0, Color::rgb(0x081226))];
    gradient(p, &night, (r.x + r.w * 0.2, r.y), (r.x + r.w * 0.75, r.bottom()));
    // Light from above.
    gradient(
        p,
        &[(0.0, Color::rgb(0xFFFFFF).alpha(0.16)), (1.0, Color::rgb(0xFFFFFF).alpha(0.0))],
        (0.0, r.y),
        (0.0, r.y + 300.0),
    );
    if !small {
        for i in 1..5 {
            let y = r.y + r.h * f64::from(i) / 5.0;
            p.rect(Rect::new(r.x, y - 1.5, r.w, 3.0), Color::rgb(0xFFFFFF).alpha(0.05));
        }
    }
    let area = |points: &Points, top: Color, bottom: Color, from: f64| {
        let line = curve(points);
        let mut shape = line.clone();
        shape.extend([(r.right() + 20.0, r.bottom()), (r.x - 20.0, r.bottom())]);
        CGContext::save_g_state(ctx);
        let path = CGMutablePath::new();
        for (i, (x, y)) in shape.iter().enumerate() {
            // SAFETY: a null transform means none.
            unsafe {
                if i == 0 {
                    CGMutablePath::move_to_point(Some(&path), std::ptr::null(), *x, *y);
                } else {
                    CGMutablePath::add_line_to_point(Some(&path), std::ptr::null(), *x, *y);
                }
            }
        }
        CGContext::add_path(ctx, Some(&path));
        CGContext::clip(ctx);
        gradient(p, &[(0.0, top), (1.0, bottom)], (0.0, from), (0.0, r.bottom()));
        CGContext::restore_g_state(ctx);
        line
    };
    // A second curve behind the first one gives depth.
    let back =
        [(80.0, 560.0), (240.0, 470.0), (380.0, 560.0), (540.0, 400.0), (700.0, 500.0), (830.0, 330.0), (950.0, 380.0)];
    let blue = Color::rgb(0x60A5FA);
    let line = area(&back, blue.alpha(0.30), blue.alpha(0.02), 330.0);
    if !small {
        p.polyline(line, 14.0, blue.alpha(0.55));
    }
    let front = [
        (80.0, 700.0),
        (250.0, 690.0),
        (350.0, 560.0),
        (450.0, 730.0),
        (590.0, 340.0),
        (710.0, 610.0),
        (810.0, 520.0),
        (950.0, 560.0),
    ];
    let cyan = Color::rgb(0x22D3EE);
    let line = area(&front, cyan.alpha(0.42), cyan.alpha(0.03), 340.0);
    let width = if small { 58.0 } else { 40.0 };
    glow(p, 44.0, cyan.alpha(0.85), 0.0, || p.polyline(line.iter().copied(), width, Color::rgb(0x67E8F9)));
    // The peak, which is what a monitor is for.
    let peak = line.iter().copied().min_by(|a, b| a.1.total_cmp(&b.1)).unwrap();
    let dot = |radius: f64| Rect::new(peak.0 - radius, peak.1 - radius, radius * 2.0, radius * 2.0);
    glow(p, 50.0, Color::rgb(0xFFFFFF).alpha(0.9), 0.0, || {
        p.ellipse(dot(if small { 62.0 } else { 46.0 }), Color::rgb(0xFFFFFF), None)
    });
    if !small {
        p.ellipse(dot(22.0), Color::rgb(0x0EA5E9), None);
    }
    CGContext::restore_g_state(ctx);
    // A thin light edge.
    CGContext::save_g_state(ctx);
    CGContext::add_path(ctx, Some(&shape));
    CGContext::set_rgb_stroke_color(ctx, 1.0, 1.0, 1.0, 0.14);
    CGContext::set_line_width(ctx, 4.0);
    CGContext::stroke_path(ctx);
    CGContext::restore_g_state(ctx);
}

/// The window of the disk image: app on the left at (165, 205), Applications on the right at (495, 205).
fn disk_image(p: &Painter) {
    let all = Rect::new(0.0, 0.0, 660.0, 420.0);
    gradient(p, &[(0.0, Color::rgb(0xF4F8FF)), (1.0, Color::rgb(0xDCE8FA))], (0.0, 0.0), (0.0, all.h));
    let ink = Color::rgb(0x0F172A);
    p.text("MinimalAD", Rect::new(0.0, 34.0, all.w, 34.0), Font::new(26.0, Weight::Semibold), ink, 0.5);
    let grey = ink.alpha(0.6);
    p.text(
        "Drag to Applications  ·  拖到“应用程序”  ·  Glisser vers Applications",
        Rect::new(0.0, 70.0, all.w, 22.0),
        Font::new(13.0, Weight::Regular),
        grey,
        0.5,
    );
    let blue = Color::rgb(0x2563EB);
    p.polyline([(275.0, 205.0), (382.0, 205.0)], 5.0, blue);
    p.polyline([(364.0, 187.0), (383.0, 205.0), (364.0, 223.0)], 5.0, blue);
}

fn save(path: &Path, b: &Bitmap, dpi: f64) {
    let mut out = BufWriter::new(fs::File::create(path).unwrap());
    let transparent = b.pixels.iter().any(|p| p >> 24 != 0xFF);
    if transparent {
        write_with_alpha(path, b);
    } else {
        encode::png(&mut out, b.width, b.height, dpi, &mut |y: usize, row: &mut [u32]| {
            row.copy_from_slice(&b.pixels[y * b.width..(y + 1) * b.width]);
        })
        .unwrap();
    }
}

/// The encoder of the app has no transparency, because screenshots have none.
fn write_with_alpha(path: &Path, b: &Bitmap) {
    use objc2::AnyThread;
    use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep};
    use objc2_foundation::NSDictionary;
    let space = CGColorSpace::with_name(Some(unsafe_srgb()));
    let info = CGBitmapInfo(CGImageAlphaInfo::PremultipliedFirst.0 | CGImageByteOrderInfo::Order32Little.0);
    // SAFETY: the pixels outlive the image, which is only used in this function.
    let image = unsafe {
        let provider =
            CGDataProvider::with_data(std::ptr::null_mut(), b.pixels.as_ptr().cast(), b.pixels.len() * 4, None);
        CGImage::new(
            b.width,
            b.height,
            8,
            32,
            b.width * 4,
            space.as_deref(),
            info,
            provider.as_deref(),
            std::ptr::null(),
            false,
            CGColorRenderingIntent::RenderingIntentDefault,
        )
        .unwrap()
    };
    let rep = NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &image);
    // SAFETY: no properties are passed.
    let data = unsafe { rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
    fs::write(path, data.unwrap().to_vec()).unwrap();
}

fn unsafe_srgb() -> &'static objc2_core_foundation::CFString {
    // SAFETY: a constant of Core Graphics.
    unsafe { kCGColorSpaceSRGB }
}

fn main() {
    let folder = std::env::args().nth(1).expect("a folder");
    let folder = Path::new(&folder);
    let set = folder.join("AppIcon.iconset");
    fs::create_dir_all(&set).unwrap();
    for points in [16u32, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let size = f64::from(points * scale);
            let b = Bitmap::draw(1024.0, 1024.0, size / 1024.0, |p| icon(p, size <= 32.0));
            let suffix = if scale == 2 { "@2x" } else { "" };
            save(&set.join(format!("icon_{points}x{points}{suffix}.png")), &b, 72.0);
        }
    }
    for scale in [1u32, 2] {
        let b = Bitmap::draw(660.0, 420.0, f64::from(scale), disk_image);
        let suffix = if scale == 2 { "@2x" } else { "" };
        save(&folder.join(format!("dmg{suffix}.png")), &b, 72.0 * f64::from(scale));
    }
}
