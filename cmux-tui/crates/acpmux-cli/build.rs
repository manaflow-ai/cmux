fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    // clap builds the complete acpmux command tree before dispatch. On Windows,
    // that exceeds the linker's 1 MiB default main-thread stack. Reserve 8 MiB.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let flag = match std::env::var("CARGO_CFG_TARGET_ENV").as_deref() {
            Ok("msvc") => "/STACK:8388608",
            _ => "-Wl,--stack,8388608",
        };
        println!("cargo:rustc-link-arg-bin=acpmux={flag}");
    }
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux")
        && std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("musl")
    {
        println!("cargo:rustc-link-arg-bin=acpmux=-Wl,-z,pack-relative-relocs");
    }
}
