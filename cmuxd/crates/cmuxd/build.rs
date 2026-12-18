use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=CMUX_GIT_SHORT_SHA");
    println!("cargo:rerun-if-env-changed=CMUX_BUILD_DATE");
    println!("cargo:rerun-if-changed=../../../.git/HEAD");

    let commit = std::env::var("CMUX_GIT_SHORT_SHA")
        .ok()
        .filter(|s| valid_hex_sha(s))
        .or_else(|| run_git(&["rev-parse", "--short=9", "HEAD"]).filter(|s| valid_hex_sha(s)))
        .unwrap_or_else(|| "000000000".to_string());

    let date = std::env::var("CMUX_BUILD_DATE")
        .ok()
        .filter(|s| valid_iso_date(s))
        .or_else(|| run_git(&["show", "-s", "--format=%cs", "HEAD"]).filter(|s| valid_iso_date(s)))
        .unwrap_or_else(|| "2026-01-01".to_string());

    let acpmux_build = format!("{commit} {date}");
    println!("cargo:rustc-env=CMUXD_BUILD_COMMIT={commit}");
    println!("cargo:rustc-env=CMUXD_BUILD_DATE={date}");
    println!("cargo:rustc-env=CMUXD_ACPMUX_BUILD={acpmux_build}");
}

fn run_git(args: &[&str]) -> Option<String> {
    let out = Command::new("git").args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8(out.stdout).ok()?.trim().to_string();
    (!s.is_empty()).then_some(s)
}

fn valid_hex_sha(s: &str) -> bool {
    (7..=40).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn valid_iso_date(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 10
        && b[4] == b'-'
        && b[7] == b'-'
        && b[0..4].iter().all(u8::is_ascii_digit)
        && b[5..7].iter().all(u8::is_ascii_digit)
        && b[8..10].iter().all(u8::is_ascii_digit)
}
