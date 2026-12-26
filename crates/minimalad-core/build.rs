//! Compiles `resources/i18n/*.json` into one static table plus a constant per key, so a missing or
//! misspelled key is a compile error and lookups are an array index.
use std::{collections::BTreeMap, env, fmt::Write, fs, path::Path};

type Table = BTreeMap<String, String>;

fn main() {
    let dir = Path::new(&env::var("CARGO_MANIFEST_DIR").unwrap()).join("../../resources/i18n");
    println!("cargo:rerun-if-changed={}", dir.display());
    let load = |name: &str| -> Table {
        let path = dir.join(name);
        println!("cargo:rerun-if-changed={}", path.display());
        serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap_or_else(|e| panic!("{name}: {e}"))
    };
    let (en, zh, fr) = (load("en.json"), load("zh-Hans.json"), load("fr.json"));
    for (name, table) in [("zh-Hans", &zh), ("fr", &fr)] {
        for key in en.keys() {
            assert!(table.contains_key(key), "{name}.json is missing {key}");
        }
        assert_eq!(table.len(), en.len(), "{name}.json has keys that en.json lacks");
    }
    let mut out = String::from("impl K {\n");
    for (i, key) in en.keys().enumerate() {
        writeln!(out, "    pub const {key}: K = K({i});").unwrap();
    }
    out.push_str("}\n");
    writeln!(out, "pub(crate) static NAMES: [&str; {}] = [", en.len()).unwrap();
    for key in en.keys() {
        writeln!(out, "    {key:?},").unwrap();
    }
    writeln!(out, "];\npub(crate) static TEXTS: [[&str; 3]; {}] = [", en.len()).unwrap();
    for key in en.keys() {
        writeln!(out, "    [{:?}, {:?}, {:?}],", en[key], zh[key], fr[key]).unwrap();
    }
    out.push_str("];\n");
    fs::write(Path::new(&env::var("OUT_DIR").unwrap()).join("i18n.rs"), out).unwrap();
}
