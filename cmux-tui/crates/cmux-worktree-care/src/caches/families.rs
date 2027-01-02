//! Which families this machine has: where each kind of data lives, how idle
//! it must be to go, and whether it can be made again.

use std::path::{Path, PathBuf};

use super::{DAY_H, Family, Kind, Source};

fn fixed(name: &'static str, root: PathBuf, per_child: bool, idle: [Option<u64>; 3]) -> Family {
    Family {
        name,
        root,
        per_child,
        idle_hours: idle,
        kind: Kind::Regenerable,
        source: Source::Fixed,
    }
}

/// The user's home and what decides where to look.
pub struct Layout<'a> {
    pub home: &'a Path,
    /// Folders agents' worktrees live under: build folders in them are the
    /// worktree pass's (trim), not this one's.
    pub worktree_roots: &'a [PathBuf],
    /// The folders whose plain clones are lane leftovers (`~/.wt/checkouts/*`).
    pub clone_roots: &'a [PathBuf],
    /// Include the agent transcript families (`~/.claude/projects`, `~/.codex/sessions`).
    /// Off unless the caller has the person's opt-in.
    pub clean_old_transcripts: bool,
}

/// The families on this machine, under `home`: the four of the first pass
/// first, so their positions stay. Roots that are absent are skipped by
/// [`super::entries`].
pub fn default_families(home: &Path) -> Vec<Family> {
    families(&Layout { home, worktree_roots: &[], clone_roots: &[], clean_old_transcripts: false })
}

/// Every family's name, for the `care.families.<name>` switches.
pub fn family_names() -> Vec<&'static str> {
    let mut names: Vec<&'static str> = Vec::new();
    let home = Path::new("/");
    for f in families(&Layout {
        home,
        worktree_roots: &[],
        clone_roots: &[],
        clean_old_transcripts: false,
    }) {
        if !names.contains(&f.name) {
            names.push(f.name);
        }
    }
    for name in crate::transcripts::FAMILIES {
        if !names.contains(&name) {
            names.push(name);
        }
    }
    names
}

/// [`default_families`] with the discovered families (build folders, clones).
pub fn families(layout: &Layout) -> Vec<Family> {
    let home = layout.home;
    let pressure_only = [None, Some(7 * DAY_H), Some(DAY_H)];
    let mut list = vec![
        fixed(
            "xcode-derived-data",
            home.join("Library/Developer/Xcode/DerivedData"),
            true,
            [Some(7 * DAY_H), Some(48), Some(12)],
        ),
        fixed("swiftpm-cache", home.join("Library/Caches/org.swift.swiftpm"), false, pressure_only),
        fixed("npm-cache", home.join(".npm/_cacache"), false, pressure_only),
        fixed("bun-cache", home.join(".bun/install/cache"), false, pressure_only),
    ];
    let more: [(&'static str, &[&str]); 6] = [
        ("pnpm-store", &[".local/share/pnpm/store", "Library/pnpm/store"]),
        ("yarn-cache", &[".cache/yarn", ".yarn/berry/cache", "Library/Caches/Yarn"]),
        ("pip-cache", &[".cache/pip", "Library/Caches/pip"]),
        ("uv-cache", &[".cache/uv", "Library/Caches/uv"]),
        ("go-build-cache", &[".cache/go-build", "Library/Caches/go-build"]),
        ("cargo-registry", &[".cargo/registry/cache", ".cargo/registry/src"]),
    ];
    for (name, roots) in more {
        for root in roots {
            list.push(fixed(name, home.join(root), false, pressure_only));
        }
    }
    for name in [
        "sccache",
        "ccache",
        "node-gyp",
        "electron",
        "zig",
        "bazel",
        "typescript",
        "esbuild",
        "turbo",
        "nx",
    ] {
        list.push(fixed("build-cache", home.join(".cache").join(name), false, pressure_only));
    }
    list.push(Family {
        name: "checkout-build-dirs",
        root: home.to_path_buf(),
        per_child: false,
        idle_hours: [Some(14 * DAY_H), Some(3 * DAY_H), Some(DAY_H)],
        kind: Kind::Regenerable,
        source: Source::BuildDirs {
            search: vec![home.to_path_buf()],
            exclude: layout.worktree_roots.to_vec(),
        },
    });
    list.push(Family {
        name: "tmp-files",
        root: PathBuf::from("/tmp"),
        per_child: true,
        idle_hours: [Some(7 * DAY_H), Some(DAY_H), Some(2)],
        kind: Kind::Regenerable,
        source: Source::TmpEntries,
    });
    list.push(Family {
        name: "lane-clones",
        root: home.join(".wt/checkouts"),
        per_child: true,
        idle_hours: [Some(14 * DAY_H), Some(3 * DAY_H), Some(DAY_H)],
        kind: Kind::Unique,
        source: Source::Clones { roots: layout.clone_roots.to_vec() },
    });
    list.push(Family {
        name: "docker-images",
        root: PathBuf::from("docker:images"),
        per_child: false,
        idle_hours: [None, Some(7 * DAY_H), Some(DAY_H)],
        kind: Kind::Regenerable,
        source: Source::Docker,
    });
    list.push(Family {
        name: "ios-simulators",
        root: PathBuf::from("simctl:unavailable"),
        per_child: false,
        idle_hours: [Some(7 * DAY_H), Some(DAY_H), Some(1)],
        kind: Kind::Regenerable,
        source: Source::Simulators,
    });
    use crate::vm_images::{Shape, Vm};
    let image_days = crate::vm_images::days();
    let [tart, lume] = crate::vm_images::MACHINES;
    for (name, root, vm, shape) in [
        (tart, home.join(".tart/vms"), Vm::Tart, Shape::Machines),
        ("tart-images", home.join(".tart/cache/OCIs"), Vm::Tart, Shape::OciImages),
        (lume, home.join(".lume"), Vm::Lume, Shape::Machines),
    ] {
        let program = PathBuf::from(if vm == Vm::Tart { "tart" } else { "lume" });
        list.push(crate::vm_images::family(name, root, vm, shape, program, image_days));
    }
    let transcript_days = crate::transcripts::days();
    let projection = home.join(".cache/cmux-projection/wt");
    list.push(Family {
        name: "projected-build-dirs",
        root: projection.clone(),
        per_child: false,
        idle_hours: [Some(3 * DAY_H), Some(DAY_H), Some(2)],
        kind: Kind::Regenerable,
        source: Source::ProjectedBuilds { roots: vec![projection] },
    });
    if layout.clean_old_transcripts {
        let [claude, codex] = crate::transcripts::FAMILIES;
        for (name, root) in
            [(claude, home.join(".claude/projects")), (codex, home.join(".codex/sessions"))]
        {
            list.push(crate::transcripts::family(name, root, transcript_days));
        }
    }
    list
}
