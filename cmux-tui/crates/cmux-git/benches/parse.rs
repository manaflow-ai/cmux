//! The git output parsers (`cmux_git::parse`) on a large change, as the diff pane reads it: a
//! 2,000-file diff (`--name-status -z`, `--numstat -z`, the unified patch with `index` lines),
//! `status --porcelain=v2 --branch -z` headers before 20,000 entries, and `ls-files -z` of
//! 50,000 paths. Each case prints the median and p99 of its timed runs after a warmup (no
//! criterion; not in the lockfile), one line per case:
//!
//! ```text
//! cargo bench -p cmux-git --bench parse
//! ```

use cmux_git::parse::{
    blob_fingerprints, branch_headers, file_list, name_status, numstat, patches,
};
use std::hint::black_box;
use std::time::Instant;

const FILES: usize = 2_000;

fn path(i: usize) -> String {
    format!("src/module_{}/sub_{}/file_{i}.rs", i % 37, i % 11)
}

fn name_status_z() -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..FILES {
        if i % 20 == 0 {
            out.extend_from_slice(format!("R087\0{}\0{}\0", path(i + 100_000), path(i)).as_bytes());
        } else {
            out.extend_from_slice(format!("{}\0{}\0", ["M", "A", "D"][i % 3], path(i)).as_bytes());
        }
    }
    out
}

fn numstat_z() -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..FILES {
        if i % 50 == 0 {
            out.extend_from_slice(format!("-\t-\t{}\0", path(i)).as_bytes());
        } else {
            out.extend_from_slice(format!("{}\t{}\t{}\0", i % 300, i % 70, path(i)).as_bytes());
        }
    }
    out
}

fn unified() -> Vec<u8> {
    let mut out = String::new();
    for i in 0..FILES {
        let p = path(i);
        out.push_str(&format!(
            "diff --git a/{p} b/{p}\nindex {i:07x}..{:07x} 100644\n--- a/{p}\n+++ b/{p}\n",
            i + 1
        ));
        for hunk in 0..3 {
            out.push_str(&format!("@@ -{0},7 +{0},8 @@ fn f{hunk}() {{\n", hunk * 40 + 1));
            for line in 0..6 {
                out.push_str(&format!(" let context_{line} = value_{line} + {hunk};\n"));
            }
            out.push_str(&format!(
                "-    old_call({i}, {hunk});\n+    new_call({i}, {hunk});\n+    extra({hunk});\n"
            ));
        }
    }
    out.into_bytes()
}

fn status_z() -> Vec<u8> {
    let mut out =
        b"# branch.oid 0123456789abcdef0123456789abcdef01234567\0# branch.head lane/feature\0\
# branch.upstream origin/lane/feature\0# branch.ab +12 -3\0"
            .to_vec();
    for i in 0..20_000 {
        out.extend_from_slice(
            format!("1 .M N... 100644 100644 100644 {i:040x} {i:040x} {}\0", path(i)).as_bytes(),
        );
    }
    out
}

fn ls_files_z() -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..50_000 {
        out.extend_from_slice(path(i).as_bytes());
        out.push(0);
    }
    out
}

fn case<T>(name: &str, runs: usize, mut f: impl FnMut() -> T) {
    for _ in 0..runs / 10 + 3 {
        black_box(f());
    }
    let mut samples: Vec<u128> = (0..runs)
        .map(|_| {
            let start = Instant::now();
            black_box(f());
            start.elapsed().as_nanos()
        })
        .collect();
    samples.sort_unstable();
    println!(
        "git_parse {name}: n={runs} median={} us p99={} us",
        samples[runs / 2] / 1000,
        samples[runs * 99 / 100] / 1000
    );
}

fn main() {
    let ns = name_status_z();
    let num = numstat_z();
    let diff = unified();
    let status = status_z();
    let files = ls_files_z();
    assert_eq!(name_status(&ns).len(), FILES);
    assert_eq!(patches(&diff).len(), FILES);
    assert_eq!(branch_headers(&status).ahead, 12);
    case("name_status_2k", 200, || name_status(black_box(&ns)));
    case("numstat_2k", 200, || numstat(black_box(&num)));
    case("patches_2k", 60, || patches(black_box(&diff)));
    case("blob_fingerprints_2k", 60, || blob_fingerprints(black_box(&diff)));
    case("branch_headers_20k", 100, || branch_headers(black_box(&status)));
    case("file_list_50k", 60, || file_list(black_box(&files)));
}
