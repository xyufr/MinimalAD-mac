//! Writers for PNG, BMP and PDF that ask for one row at a time, so a picture of any height needs little memory.
use flate2::{write::ZlibEncoder, Compression, Crc};
use std::io::{self, Write};

/// Fills a row of pixels; rows are asked for from top to bottom unless a writer says otherwise.
pub trait Rows {
    fn row(&mut self, y: usize, out: &mut [u32]);
}

impl<F: FnMut(usize, &mut [u32])> Rows for F {
    fn row(&mut self, y: usize, out: &mut [u32]) {
        self(y, out);
    }
}

fn to_rgb(row: &[u32], out: &mut [u8]) {
    for (p, o) in row.iter().zip(out.as_chunks_mut::<3>().0) {
        let [b, g, r, _] = p.to_le_bytes();
        *o = [r, g, b];
    }
}

/// Splits the compressed stream into IDAT chunks.
struct Idat<W: Write> {
    out: W,
    buffer: Vec<u8>,
}

impl<W: Write> Write for Idat<W> {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        self.buffer.extend_from_slice(data);
        if self.buffer.len() >= 1 << 16 {
            self.flush()?;
        }
        Ok(data.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        if !self.buffer.is_empty() {
            chunk(&mut self.out, b"IDAT", &self.buffer)?;
            self.buffer.clear();
        }
        Ok(())
    }
}

fn chunk(out: &mut impl Write, kind: &[u8; 4], data: &[u8]) -> io::Result<()> {
    let mut crc = Crc::new();
    crc.update(kind);
    crc.update(data);
    out.write_all(&(data.len() as u32).to_be_bytes())?;
    out.write_all(kind)?;
    out.write_all(data)?;
    out.write_all(&crc.sum().to_be_bytes())
}

/// Opaque 24-bit PNG. `dpi` is stored so that Retina captures keep their size in points.
pub fn png(out: &mut impl Write, w: usize, h: usize, dpi: f64, rows: &mut impl Rows) -> io::Result<()> {
    out.write_all(b"\x89PNG\r\n\x1a\n")?;
    let mut head = Vec::with_capacity(13);
    head.extend((w as u32).to_be_bytes());
    head.extend((h as u32).to_be_bytes());
    head.extend([8, 2, 0, 0, 0]);
    chunk(out, b"IHDR", &head)?;
    chunk(out, b"sRGB", &[0])?;
    let per_meter = ((dpi / 0.0254).round() as u32).to_be_bytes();
    chunk(out, b"pHYs", &[&per_meter[..], &per_meter[..], &[1]].concat())?;

    let mut z = ZlibEncoder::new(Idat { out: &mut *out, buffer: Vec::with_capacity(1 << 17) }, Compression::new(4));
    let mut pixels = vec![0; w];
    let (mut above, mut now) = (vec![0u8; w * 3], vec![0u8; w * 3]);
    // Filter byte first, then the filtered row, for the Up (2) and Sub (1) filters.
    let (mut up, mut sub) = (vec![2u8; w * 3 + 1], vec![1u8; w * 3 + 1]);
    for y in 0..h {
        rows.row(y, &mut pixels);
        to_rgb(&pixels, &mut now);
        for ((o, a), b) in up[1..].iter_mut().zip(&now).zip(&above) {
            *o = a.wrapping_sub(*b);
        }
        sub[1..4].copy_from_slice(&now[..3]);
        for ((o, a), b) in sub[4..].iter_mut().zip(&now[3..]).zip(&now) {
            *o = a.wrapping_sub(*b);
        }
        let cost = |line: &[u8]| line[1..].iter().map(|&b| u64::from((b as i8).unsigned_abs())).sum::<u64>();
        z.write_all(if cost(&up) <= cost(&sub) { &up } else { &sub })?;
        std::mem::swap(&mut above, &mut now);
    }
    z.finish()?.flush()?;
    chunk(out, b"IEND", &[])
}

/// 24-bit BMP. Rows are asked for from bottom to top.
pub fn bmp(out: &mut impl Write, w: usize, h: usize, dpi: f64, rows: &mut impl Rows) -> io::Result<()> {
    let stride = (w * 3).next_multiple_of(4);
    let size = u32::try_from(stride * h + 54).map_err(|_| io::Error::other("The picture is too large for BMP."))?;
    let per_meter = ((dpi / 0.0254).round() as u32).to_le_bytes();
    let mut head = Vec::with_capacity(54);
    head.extend(b"BM");
    head.extend(size.to_le_bytes());
    head.extend([0; 4]);
    head.extend([54u32, 40, w as u32, h as u32].iter().flat_map(|v| v.to_le_bytes()));
    head.extend([1, 0, 24, 0, 0, 0, 0, 0]);
    head.extend((size - 54).to_le_bytes());
    head.extend([&per_meter[..], &per_meter[..], &[0; 8]].concat());
    out.write_all(&head)?;
    let mut pixels = vec![0; w];
    let mut line = vec![0u8; stride];
    for y in (0..h).rev() {
        rows.row(y, &mut pixels);
        for (p, o) in pixels.iter().zip(line.as_chunks_mut::<3>().0) {
            o.copy_from_slice(&p.to_le_bytes()[..3]);
        }
        out.write_all(&line)?;
    }
    Ok(())
}

// PDF units are 1/72 inch.
const A4: (f64, f64) = (595.28, 841.89);
const MARGIN: f64 = 24.0;

struct Counted<'a, W: Write> {
    out: &'a mut W,
    position: usize,
    objects: Vec<usize>,
}

impl<W: Write> Counted<'_, W> {
    fn put(&mut self, data: impl AsRef<[u8]>) -> io::Result<()> {
        self.position += data.as_ref().len();
        self.out.write_all(data.as_ref())
    }
    fn object(&mut self, body: &str) -> io::Result<()> {
        self.objects.push(self.position);
        self.put(format!("{} 0 obj\n{body}", self.objects.len()))
    }
}

/// Lossless PDF with A4 pages. Tall pictures are split at plain rows. Rows near page ends are asked for repeatedly.
pub fn pdf(out: &mut impl Write, w: usize, h: usize, rows: &mut impl Rows) -> io::Result<()> {
    let landscape = w > h;
    let (page_w, page_h) = if landscape { (A4.1, A4.0) } else { A4 };
    let mut scale = ((page_w - 2.0 * MARGIN) / w as f64).min(0.75);
    let mut per_page = (((page_h - 2.0 * MARGIN) / scale) as usize).max(1);
    if landscape && h > per_page {
        scale = (page_h - 2.0 * MARGIN) / h as f64;
        per_page = h;
    }
    let mut pixels = vec![0; w];
    let pages = split_rows(h, per_page, |y| {
        rows.row(y, &mut pixels);
        color_changes(&pixels)
    });

    let mut o = Counted { out, position: 0, objects: Vec::new() };
    o.put(b"%PDF-1.4\n%\xE2\xE3\xCF\xD3\n")?;
    o.object("<</Type/Catalog/Pages 2 0 R>>\nendobj\n")?;
    let kids: Vec<String> = (0..pages.len()).map(|i| format!("{} 0 R", 3 + i * 3)).collect();
    o.object(&format!("<</Type/Pages/Count {}/Kids[{}]>>\nendobj\n", pages.len(), kids.join(" ")))?;
    let (mut above, mut now, mut line) = (vec![0u8; w * 3], vec![0u8; w * 3], vec![2u8; w * 3 + 1]);
    for (i, &(start, count)) in pages.iter().enumerate() {
        let id = 3 + i * 3;
        o.object(&format!(
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 {page_w} {page_h}]/Resources<</XObject<</I {} 0 R>>>>\
             /Contents {} 0 R>>\nendobj\n",
            id + 2,
            id + 1
        ))?;
        let (dw, dh) = (w as f64 * scale, count as f64 * scale);
        let place = format!("q {dw:.3} 0 0 {dh:.3} {:.3} {:.3} cm /I Do Q", (page_w - dw) / 2.0, page_h - MARGIN - dh);
        o.object(&format!("<</Length {}>>\nstream\n{place}\nendstream\nendobj\n", place.len()))?;
        let mut z = ZlibEncoder::new(Vec::new(), Compression::new(6));
        above.fill(0);
        for y in start..start + count {
            rows.row(y, &mut pixels);
            to_rgb(&pixels, &mut now);
            for ((o, a), b) in line[1..].iter_mut().zip(&now).zip(&above) {
                *o = a.wrapping_sub(*b);
            }
            z.write_all(&line)?;
            std::mem::swap(&mut above, &mut now);
        }
        let data = z.finish()?;
        o.object(&format!(
            "<</Type/XObject/Subtype/Image/Width {w}/Height {count}/ColorSpace/DeviceRGB/BitsPerComponent 8\
             /Filter/FlateDecode/DecodeParms<</Predictor 15/Colors 3/Columns {w}>>/Length {}>>\nstream\n",
            data.len()
        ))?;
        o.put(data)?;
        o.put("\nendstream\nendobj\n")?;
    }
    let (table, count) = (o.position, o.objects.len() + 1);
    let entries: String = o.objects.iter().map(|at| format!("{at:010} 00000 n \n")).collect();
    o.put(format!(
        "xref\n0 {count}\n0000000000 65535 f \n{entries}trailer\n<</Size {count}/Root 1 0 R>>\n\
         startxref\n{table}\n%%EOF\n"
    ))
}

/// Ends each page at the plainest row in its last quarter, so that lines of text are not cut. Returns (start, rows).
pub fn split_rows(h: usize, per_page: usize, mut detail: impl FnMut(usize) -> usize) -> Vec<(usize, usize)> {
    let mut pages = Vec::new();
    let mut start = 0;
    while h - start > per_page {
        let mut end = start + per_page;
        let mut least = usize::MAX;
        for y in (start + per_page * 3 / 4 + 1..=start + per_page).rev() {
            let d = detail(y - 1);
            if d < least {
                (least, end) = (d, y);
            }
            if least == 0 {
                break;
            }
        }
        pages.push((start, end - start));
        start = end;
    }
    pages.push((start, h - start));
    pages
}

fn color_changes(row: &[u32]) -> usize {
    let channel = |p: u32, s: u32| (p >> s & 255) as i32;
    let distance = |a: u32, b: u32| [0, 8, 16].iter().map(|&s| (channel(a, s) - channel(b, s)).abs()).sum::<i32>();
    row.windows(2).filter(|p| distance(p[0], p[1]) > 30).count()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn picture(y: usize, row: &mut [u32]) {
        for (x, p) in row.iter_mut().enumerate() {
            *p = 0xFF00_0000 | (((x * 5) & 255) << 16 | ((y * 2) & 255) << 8 | 128) as u32;
        }
    }

    #[test]
    fn pages_end_at_plain_rows() {
        assert_eq!(split_rows(180, 100, |y| if y == 84 { 0 } else { 10 }), [(0, 85), (85, 95)]);
        assert_eq!(split_rows(100, 100, |_| 0), [(0, 100)]);
    }

    /// macOS itself must be able to read the files, with the right size.
    #[test]
    fn files_open_in_macos() {
        let dir = std::env::temp_dir().join(format!("minimalad-test-encode-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut files: Vec<(&str, Vec<u8>)> = vec![("a.png", vec![]), ("a.bmp", vec![]), ("a.pdf", vec![])];
        png(&mut files[0].1, 41, 3000, 144.0, &mut picture).unwrap();
        bmp(&mut files[1].1, 41, 3000, 144.0, &mut picture).unwrap();
        pdf(&mut files[2].1, 41, 3000, &mut picture).unwrap();
        for (name, data) in files {
            let path = dir.join(name);
            std::fs::write(&path, data).unwrap();
            let out = Command::new("/usr/bin/sips").args(["-g", "pixelWidth", "-g", "pixelHeight"]).arg(&path).output();
            let text = String::from_utf8(out.unwrap().stdout).unwrap();
            let expected = if name == "a.pdf" { ["595", "841"] } else { ["41", "3000"] };
            assert!(expected.iter().all(|e| text.contains(e)), "{name}: {text}");
        }
        // Pixels survive a round trip through ImageIO.
        let copy = dir.join("b.bmp");
        let png = dir.join("a.png");
        let ok = Command::new("/usr/bin/sips").args(["-s", "format", "bmp"]).arg(&png).arg("--out").arg(&copy).output();
        assert!(ok.unwrap().status.success());
        let data = std::fs::read(copy).unwrap();
        let start = u32::from_le_bytes(data[10..14].try_into().unwrap()) as usize;
        let depth = u16::from_le_bytes(data[28..30].try_into().unwrap()) as usize / 8;
        // A negative height means that the first row in the file is the top one.
        let top_down = i32::from_le_bytes(data[22..26].try_into().unwrap()) < 0;
        let stored = &data[start..];
        let mut expected = vec![0; 41];
        picture(if top_down { 0 } else { 2999 }, &mut expected);
        for (x, p) in expected.iter().enumerate() {
            assert_eq!(stored[x * depth..x * depth + 3], p.to_le_bytes()[..3], "pixel {x}");
        }
    }
}
