//! npm into the public shared tier (hq `docs/design/cold-storage-and-shared-tier.md`, P1): a
//! `package-lock.json` pins each registry tarball by sha512 `integrity`; npm's own cache holds
//! those bytes by the same digest; once published, a `node_modules` file is a public ref.

use base64::Engine as _;
use cmux_cas::cold::{Body, ColdManifest};
use cmux_cas::public::{
    Public, npm_cacache_path, npm_lock_integrities, npm_pack_name, sri_sha512_hex,
};
use sha2::Digest as _;
use std::collections::BTreeMap;

fn noise(seed: u64, n: usize) -> Vec<u8> {
    let mut x = seed;
    (0..n)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

fn tgz(files: &[(&str, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    {
        let gz = flate2::write::GzEncoder::new(&mut out, flate2::Compression::fast());
        let mut t = tar::Builder::new(gz);
        for (p, b) in files {
            let mut h = tar::Header::new_gnu();
            h.set_size(b.len() as u64);
            h.set_mode(0o644);
            h.set_cksum();
            t.append_data(&mut h, p, *b).unwrap();
        }
        t.into_inner().unwrap().finish().unwrap();
    }
    out
}

fn sri(b: &[u8]) -> String {
    format!("sha512-{}", base64::engine::general_purpose::STANDARD.encode(sha2::Sha512::digest(b)))
}

fn hex512(b: &[u8]) -> String {
    sha2::Sha512::digest(b).iter().map(|x| format!("{x:02x}")).collect()
}

#[test]
fn sri_decodes_to_the_sha512_hex() {
    let b = b"left-pad";
    assert_eq!(sri_sha512_hex(&sri(b)).unwrap(), hex512(b));
    // One of several digests; npm writes sha1 alongside on old locks.
    let both = format!("sha1-AAAAAAAAAAAAAAAAAAAAAAAAAAA= {}", sri(b));
    assert_eq!(sri_sha512_hex(&both).unwrap(), hex512(b));
    assert_eq!(sri_sha512_hex("sha1-AAAAAAAAAAAAAAAAAAAAAAAAAAA="), None);
    assert_eq!(sri_sha512_hex("sha512-not*base64"), None);
}

#[test]
fn a_v3_lock_names_registry_pins_and_skips_the_rest() {
    let (a, b) = (sri(b"a"), sri(b"b"));
    let lock = format!(
        r#"{{"lockfileVersion":3,"packages":{{
        "":{{"name":"app","version":"1.0.0"}},
        "node_modules/left-pad":{{"version":"1.3.0","resolved":"https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz","integrity":"{a}"}},
        "node_modules/x/node_modules/@s/y":{{"version":"2.0.0","resolved":"https://registry.npmjs.org/@s/y/-/y-2.0.0.tgz","integrity":"{b}"}},
        "node_modules/again/node_modules/left-pad":{{"version":"1.3.0","resolved":"https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz","integrity":"{a}"}},
        "node_modules/local":{{"resolved":"packages/local","link":true}},
        "node_modules/fromfile":{{"version":"0.1.0","resolved":"file:../fromfile-0.1.0.tgz","integrity":"{a}"}},
        "node_modules/fromgit":{{"version":"0.2.0","resolved":"git+ssh://git@github.com/o/r.git#abc"}},
        "node_modules/old":{{"version":"0.0.1","resolved":"https://registry.npmjs.org/old/-/old-0.0.1.tgz","integrity":"sha1-AAAAAAAAAAAAAAAAAAAAAAAAAAA="}},
        "node_modules/x/node_modules/bundled":{{"version":"1.0.0","inBundle":true,"integrity":"{b}"}}
    }}}}"#
    );
    let pins: Vec<_> =
        npm_lock_integrities(&lock).unwrap().into_iter().map(|(n, v, c)| (n, v, c.hex)).collect();
    assert_eq!(
        pins,
        vec![
            ("@s/y".to_string(), "2.0.0".to_string(), hex512(b"b")),
            ("left-pad".to_string(), "1.3.0".to_string(), hex512(b"a")),
        ]
    );
}

#[test]
fn a_v1_lock_reads_nested_dependencies() {
    let (a, b) = (sri(b"a"), sri(b"b"));
    let lock = format!(
        r#"{{"lockfileVersion":1,"dependencies":{{
        "top":{{"version":"1.0.0","resolved":"https://registry.npmjs.org/top/-/top-1.0.0.tgz","integrity":"{a}",
            "dependencies":{{"inner":{{"version":"0.3.0","integrity":"{b}"}}}}}}
    }}}}"#
    );
    let names: Vec<_> = npm_lock_integrities(&lock).unwrap().into_iter().map(|p| p.0).collect();
    assert_eq!(names, vec!["inner", "top"]);
}

#[test]
fn pack_names_follow_npm_pack() {
    assert_eq!(npm_pack_name("left-pad", "1.3.0"), "left-pad-1.3.0.tgz");
    assert_eq!(npm_pack_name("@types/node", "22.0.0"), "types-node-22.0.0.tgz");
}

/// The whole route the CLI takes, on npm's real cache layout: a lock, a cacache holding the
/// tarball by its sha512, publish with strip 1, and then a disk's `node_modules` copy of the file
/// is a public ref for two tenants while their private file stays tenant-keyed.
#[test]
fn a_cached_npm_tarball_publishes_and_node_modules_becomes_refs() {
    let lib = noise(7, 300_000);
    let pkg_json = br#"{"name":"left-pad","version":"1.3.0"}"#.to_vec();
    let tarball = tgz(&[("package/index.js", &lib), ("package/package.json", &pkg_json)]);
    let work = tempfile::tempdir().unwrap();
    let cacache = work.path().join("_cacache");
    let at = npm_cacache_path(&cacache, &hex512(&tarball)).unwrap();
    std::fs::create_dir_all(at.parent().unwrap()).unwrap();
    std::fs::write(&at, &tarball).unwrap();
    // A second, tampered entry in the cache under the wrong digest is refused, not published.
    let liar = tgz(&[("package/index.js", b"evil")]);
    let liar_pin = sri(b"what the lock says");
    let liar_at = npm_cacache_path(&cacache, &sri_sha512_hex(&liar_pin).unwrap()).unwrap();
    std::fs::create_dir_all(liar_at.parent().unwrap()).unwrap();
    std::fs::write(&liar_at, &liar).unwrap();
    let lock = work.path().join("package-lock.json");
    std::fs::write(
        &lock,
        format!(
            r#"{{"lockfileVersion":3,"packages":{{
            "node_modules/left-pad":{{"version":"1.3.0","resolved":"https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz","integrity":"{}"}},
            "node_modules/liar":{{"version":"9.9.9","resolved":"https://registry.npmjs.org/liar/-/liar-9.9.9.tgz","integrity":"{liar_pin}"}},
            "node_modules/absent":{{"version":"0.0.1","resolved":"https://registry.npmjs.org/absent/-/absent-0.0.1.tgz","integrity":"{}"}}
        }}}}"#,
            sri(&tarball),
            sri(b"never cached")
        ),
    )
    .unwrap();
    let tier = work.path().join("tier");
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_cas-publish-public"))
        .args(["npm-lock", "--dir"])
        .arg(&tier)
        .arg("--lock")
        .arg(&lock)
        .arg("--cacache")
        .arg(&cacache)
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let report: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(report["published"], 1);
    assert_eq!(report["refused"], 1);
    assert_eq!(report["missing"], 1);
    assert_eq!(report["files"], 2);

    // Idempotent: a second run publishes the same entry, adds nothing to the index.
    let again = std::process::Command::new(env!("CARGO_BIN_EXE_cas-publish-public"))
        .args(["npm-lock", "--dir"])
        .arg(&tier)
        .arg("--lock")
        .arg(&lock)
        .arg("--cacache")
        .arg(&cacache)
        .output()
        .unwrap();
    assert!(again.status.success());
    let public = Public::new(&tier);
    assert_eq!(public.entries().unwrap().len(), 1);

    let index = public.index().unwrap();
    let private = noise(8, 200_000);
    let tree: BTreeMap<String, (Vec<u8>, bool)> = [
        ("app/node_modules/left-pad/index.js".to_string(), (lib, false)),
        ("app/src/main.js".to_string(), (private, false)),
    ]
    .into_iter()
    .collect();
    let (ma, sa) = ColdManifest::build(&tree, &[1u8; 32], &index, |_, _| Ok(())).unwrap();
    let (mb, _) = ColdManifest::build(&tree, &[2u8; 32], &index, |_, _| Ok(())).unwrap();
    let by = |m: &ColdManifest, p: &str| m.files.iter().find(|f| f.path == p).unwrap().clone();
    let (ra, rb) = (
        by(&ma, "app/node_modules/left-pad/index.js"),
        by(&mb, "app/node_modules/left-pad/index.js"),
    );
    assert!(matches!(ra.body, Body::Public { .. }));
    assert_eq!(ra, rb);
    assert!(matches!(by(&ma, "app/src/main.js").body, Body::Tenant { .. }));
    assert_eq!((sa.ref_files, sa.tenant_files), (1, 1));
}
