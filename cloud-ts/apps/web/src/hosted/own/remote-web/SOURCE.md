# cmux-remote-web, compiled

The page's end of the encrypted connection to one of the person's own machines. Made from
`cmux-tui/crates/cmux-remote-web` at commit `f9a610166e7da905521caf27afe138a5e50858f5`:

    cargo build -p cmux-remote-web --target wasm32-unknown-unknown --release
    wasm-bindgen --target web --out-dir OUT cmux_remote_web.wasm     # wasm-bindgen 0.2.130
    gzip -9 -n cmux_remote_web_bg.wasm

SHA-256 of the `.wasm` before gzip: `910b6a94311152396c53e5e61570cc5fd4d8d8e9f81d3847ea52615d3e9149bd`.
Do not edit these files. Make them again when the crate changes.
