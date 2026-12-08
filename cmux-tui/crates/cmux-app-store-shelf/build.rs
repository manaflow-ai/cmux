fn main() {
    const DAEMON_ENV: &str = "CARGO_BIN_EXE_cmux-tui";
    println!("cargo:rerun-if-env-changed={DAEMON_ENV}");
    println!("cargo:rustc-check-cfg=cfg(cmux_shelf_daemon)");
    if std::env::var_os(DAEMON_ENV).is_some() {
        println!("cargo:rustc-cfg=cmux_shelf_daemon");
    }
}
