//! Writes the `.DS_Store` that tells Finder how to show the mounted disk image: `dmg_layout <volume>`.
//! Doing it here needs neither Finder nor AppleScript, so it also works on build servers.
use objc2_foundation::{NSString, NSURLBookmarkCreationOptions, NSURL};
use plist::{Dictionary, Value};
use std::path::Path;

fn record(name: &str, code: &[u8; 4], kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let name: Vec<u16> = name.encode_utf16().collect();
    let mut out = (name.len() as u32).to_be_bytes().to_vec();
    out.extend(name.iter().flat_map(|c| c.to_be_bytes()));
    out.extend(code);
    out.extend(kind);
    if kind == b"blob" {
        out.extend((data.len() as u32).to_be_bytes());
    }
    out.extend(data);
    out
}

fn binary(entries: Vec<(&str, Value)>) -> Vec<u8> {
    let dict: Dictionary = entries.into_iter().map(|(k, v)| (k.to_string(), v)).collect();
    let mut out = Vec::new();
    Value::Dictionary(dict).to_writer_binary(&mut out).unwrap();
    out
}

fn position(x: u32, y: u32) -> Vec<u8> {
    [x, y, 0xFFFF_FFFF, 0xFFFF_0000].iter().flat_map(|v| v.to_be_bytes()).collect()
}

/// One leaf page in the "buddy allocator" container of Finder. All addresses are relative to byte 4 of the file.
fn store(records: &[Vec<u8>]) -> Vec<u8> {
    let be = |values: &[u32]| values.iter().flat_map(|v| v.to_be_bytes()).collect::<Vec<u8>>();
    let mut file = vec![0u8; 4 + 8192];
    let mut put = |at: usize, data: &[u8]| file[4 + at..4 + at + data.len()].copy_from_slice(data);
    // Where things are: 0 header, 32 tree description, 2048 list of blocks, 4096 the page with the records.
    put(0, b"Bud1");
    put(4, &be(&[2048, 2048, 2048, 0x100C, 0x87, 0x200B, 0]));
    put(32, &be(&[2, 0, records.len() as u32, 1, 0x1000]));
    let mut blocks = be(&[3, 0]);
    let mut addresses = vec![2048 | 11, 32 | 5, 4096 | 12];
    addresses.resize(256, 0);
    blocks.extend(be(&addresses));
    blocks.extend(be(&[1]));
    blocks.push(4);
    blocks.extend(b"DSDB");
    blocks.extend(be(&[1]));
    for power in 0..32u32 {
        // Free space: one block of each size from 64 to 1024, and of each size from 8192 up.
        match power {
            6..=10 | 13..=30 => blocks.extend(be(&[1, 1 << power])),
            _ => blocks.extend(be(&[0])),
        }
    }
    put(2048, &blocks);
    let mut page = be(&[0, records.len() as u32]);
    page.extend(records.concat());
    assert!(page.len() <= 4096, "the records need a second page");
    put(4096, &page);
    file[3] = 1;
    file
}

fn main() {
    let volume = std::env::args().nth(1).expect("the mounted volume");
    let volume = Path::new(&volume);
    let picture = volume.join(".background/dmg.tiff");
    assert!(picture.is_file(), "{picture:?}");
    let url = NSURL::fileURLWithPath(&NSString::from_str(&picture.to_string_lossy()));
    let bookmark = url
        .bookmarkDataWithOptions_includingResourceValuesForKeys_relativeToURL_error(
            NSURLBookmarkCreationOptions::empty(),
            None,
            None,
        )
        .unwrap()
        .to_vec();
    let window = binary(vec![
        ("ContainerShowSidebar", false.into()),
        ("ShowPathbar", false.into()),
        ("ShowSidebar", false.into()),
        ("ShowStatusBar", false.into()),
        ("ShowTabView", false.into()),
        ("ShowToolbar", false.into()),
        ("SidebarWidth", 0.into()),
        ("WindowBounds", "{{240, 180}, {660, 448}}".into()),
    ]);
    let icons = binary(vec![
        ("arrangeBy", "none".into()),
        ("backgroundColorBlue", 1.0.into()),
        ("backgroundColorGreen", 1.0.into()),
        ("backgroundColorRed", 1.0.into()),
        ("backgroundType", 2.into()),
        ("gridOffsetX", 0.0.into()),
        ("gridOffsetY", 0.0.into()),
        ("gridSpacing", 100.0.into()),
        ("iconSize", 112.0.into()),
        ("labelOnBottom", true.into()),
        ("showIconPreview", true.into()),
        ("showItemInfo", false.into()),
        ("textSize", 13.0.into()),
        ("viewOptionsVersion", 1.into()),
    ]);
    // Sorted by name and code, as Finder expects.
    let records = [
        record(".", b"bwsp", b"blob", &window),
        record(".", b"icvp", b"blob", &icons),
        record(".", b"pBBk", b"blob", &bookmark),
        record(".", b"vSrn", b"long", &1u32.to_be_bytes()),
        record("Applications", b"Iloc", b"blob", &position(495, 205)),
        record("MinimalAD.app", b"Iloc", b"blob", &position(165, 205)),
    ];
    std::fs::write(volume.join(".DS_Store"), store(&records)).unwrap();
}
