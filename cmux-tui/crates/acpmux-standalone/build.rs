fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let os = std::env::var("CARGO_CFG_TARGET_OS");
    if os.as_deref() == Ok("windows") {
        let flag = match std::env::var("CARGO_CFG_TARGET_ENV").as_deref() {
            Ok("msvc") => "/STACK:8388608",
            _ => "-Wl,--stack,8388608",
        };
        println!("cargo:rustc-link-arg-bins={flag}");
    }
    // A GNU build id note, so perf, gdb and debuginfod can match a running
    // daemon to the unstripped build of the same commit. Without one the
    // shipped Linux binary (zig's linker drops .symtab too) left a third of a
    // daemon profile unnamed (tests/elf_build_id.rs). The note is 36 bytes in
    // a PT_NOTE segment, which strip keeps.
    if os.as_deref() == Ok("linux") {
        println!("cargo:rustc-link-arg-bins=-Wl,--build-id=sha1");
    }
}
