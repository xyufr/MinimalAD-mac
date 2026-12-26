//! Writes pictures to files and the clipboard.
use minimalad_image_editor::encode::{self, Rows};
use minimalad_platform_macos::picture::Picture;
use std::{
    fs::File,
    io::{self, BufWriter, Write},
    path::Path,
};

pub const FORMATS: [&str; 4] = ["png", "jpg", "bmp", "pdf"];

/// Writes next to the target first, so that a failure never leaves half a file under the final name.
pub fn write_file(path: &Path, write: impl FnOnce(&mut BufWriter<File>) -> io::Result<()>) -> io::Result<()> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let part = path.with_file_name(format!(".{name}.{}.part", std::process::id()));
    let done = File::options().write(true).create_new(true).open(&part).and_then(|f| {
        let mut out = BufWriter::with_capacity(1 << 18, f);
        write(&mut out)?;
        out.flush()?;
        std::fs::rename(&part, path)
    });
    if done.is_err() {
        // Only the unfinished file that was created above.
        let _ = std::fs::remove_file(&part);
    }
    done
}

/// The extension chooses the format; PNG is the default.
pub fn write_rows(path: &Path, w: usize, h: usize, dpi: f64, rows: &mut impl Rows) -> io::Result<()> {
    let extension = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    write_file(path, |out| match extension.as_str() {
        "bmp" => encode::bmp(out, w, h, dpi, rows),
        "pdf" => encode::pdf(out, w, h, rows),
        "jpg" | "jpeg" => {
            let mut pixels = vec![0; w * h];
            pixels.chunks_exact_mut(w).enumerate().for_each(|(y, row)| rows.row(y, row));
            let data = Picture::new(w, h, pixels).jpeg();
            out.write_all(&data.ok_or_else(|| io::Error::other("JPEG"))?)
        }
        _ => encode::png(out, w, h, dpi, rows),
    })
}

pub fn write_picture(path: &Path, p: &Picture, scale: f64) -> io::Result<()> {
    write_rows(path, p.width, p.height, 72.0 * scale, &mut |y: usize, out: &mut [u32]| out.copy_from_slice(p.row(y)))
}

pub fn png(p: &Picture, scale: f64) -> Vec<u8> {
    let mut out = Vec::new();
    let mut rows = |y: usize, row: &mut [u32]| row.copy_from_slice(p.row(y));
    encode::png(&mut out, p.width, p.height, 72.0 * scale, &mut rows).expect("writing to memory");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_format_and_no_leftovers() {
        let dir = std::env::temp_dir().join(format!("minimalad-test-output-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = Picture::new(20, 10, vec![0xFF10_2030; 200]);
        for (format, magic) in FORMATS.iter().zip([&b"\x89PNG"[..], b"\xFF\xD8", b"BM", b"%PDF"]) {
            let path = dir.join(format!("shot.{format}"));
            write_picture(&path, &p, 2.0).unwrap();
            assert!(std::fs::read(&path).unwrap().starts_with(magic), "{format}");
        }
        assert!(write_picture(&dir.join("missing/shot.png"), &p, 1.0).is_err());
        let names: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names.len(), 4, "{names:?}");
    }
}
