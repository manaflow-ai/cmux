use std::env;
use std::fs;
use std::io;
use std::path::PathBuf;

fn main() -> io::Result<()> {
    println!("cargo:rerun-if-changed=hosts.txt");
    let manifest_dir = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap_or_default());
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").unwrap_or_default());
    let raw = fs::read_to_string(manifest_dir.join("hosts.txt"))?;
    let mut stripped = String::with_capacity(4096);
    for line in raw.lines() {
        let trimmed = line.trim();
        if !trimmed.is_empty() && !trimmed.starts_with('#') {
            stripped.push_str(trimmed);
            stripped.push('\n');
        }
    }
    fs::write(out_dir.join("hosts-stripped.txt"), stripped)
}
