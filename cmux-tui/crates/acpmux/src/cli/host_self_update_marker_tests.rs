//! `host self-update` with the build controller's channel marker: the marker
//! that is on decides, the R2 channel that is newer decides over it, and a
//! marker that cannot be used leaves the R2 channel deciding.

use super::*;

#[tokio::test]
async fn a_marker_that_is_on_decides_acpmuxs_build_over_the_r2_channel() {
    let peer = FakePeer::new("self-marker-on");
    let r2s = fake_acpmux(STALE, Some(STALE));
    let new = fake_acpmux(NEW, Some(NEW));
    let files = with_marker(serving(&r2s), "on", &new);
    let plan = ready_from_controller(&peer, &files).await;
    assert_eq!(plan.picked.source, Source::Controller);
    assert_eq!(plan.picked.source.name(), "controller");
    assert_eq!(plan.picked.marker_skipped, None);
    assert_eq!(
        (plan.commit.as_str(), plan.sha256.as_str()),
        (MARKER_COMMIT, sha_of(&new).as_str())
    );
    let asked = files.asked();
    assert_eq!(asked[0], signed_url(CHANNEL).unwrap(), "the signed R2 channel is tried first");
    assert_eq!(
        asked[1],
        channel_url(CHANNEL).unwrap(),
        "pre-ratchet falls back to the legacy R2 channel"
    );
    assert!(asked.contains(&artifact_url(&sha_of(&new))), "{asked:?}");
    assert!(asked.contains(&presigned(&sha_of(&new))), "{asked:?}");
    assert!(!asked.contains(&binary_url()), "the R2 binary is not downloaded: {asked:?}");
    let up = apply(&peer, &plan, TARGET, true);
    assert_eq!((up.outcome, up.build.as_deref()), (Outcome::Updated, Some(NEW)), "{up:?}");
    assert_eq!(peer.read(".local/bin/acpmux"), new);
    drop(plan);

    // The next run finds the marker's build installed: nothing is downloaded.
    let files = with_marker(serving(&r2s), "on", &new);
    let plan = ready_from_controller(&peer, &files).await;
    assert!(matches!(&plan.step, Step::Current(Some(build)) if build == NEW));
    assert!(!files.asked().iter().any(|u| u.contains("/v1/artifacts/")));
}

/// `files` with `url`'s JSON body given `"committed_at": at`.
fn committed(mut files: Files, url: &str, at: &str) -> Files {
    let body = files.bodies.get_mut(url).expect("a body to stamp");
    let mut doc: Value = serde_json::from_slice(body).unwrap();
    doc["committed_at"] = json!(at);
    *body = doc.to_string().into_bytes();
    files
}

/// On 2026-11-29 the controller's marker stood on one commit for 5 hours while the R2
/// channel moved on, and every lane host kept the marker's build (17853 s behind the
/// branch). When both name their commit's committer time, the later one decides.
#[tokio::test]
async fn an_r2_channel_newer_than_the_marker_decides_acpmuxs_build() {
    let r2s = fake_acpmux(NEW, Some(NEW));
    let markers = fake_acpmux(STALE, Some(STALE));
    let stamped = |r2_at: Option<&str>, marker_at: Option<&str>| {
        let mut files = with_marker(serving(&r2s), "on", &markers);
        if let Some(at) = r2_at {
            files = committed(files, &channel_url(CHANNEL).unwrap(), at);
        }
        if let Some(at) = marker_at {
            files = committed(files, &marker_url(), at);
        }
        files
    };

    let peer = FakePeer::new("self-r2-newer");
    let files = stamped(Some("2026-11-29T04:14:00Z"), Some("2026-11-28T23:00:00+00:00"));
    let plan = ready_from_controller(&peer, &files).await;
    assert_eq!(plan.picked.source, Source::R2, "{:?}", plan.picked);
    let why = plan.picked.marker_skipped.clone().unwrap_or_default();
    assert!(why.contains("newer than the marker"), "{why}");
    assert_eq!((plan.commit.as_str(), plan.sha256.as_str()), (COMMIT, sha_of(&r2s).as_str()));
    assert!(
        !files.asked().iter().any(|u| u.contains("/v1/artifacts/")),
        "the marker's build is not fetched"
    );
    drop(plan);

    // The marker newer, either time missing or unreadable: the marker decides, as before.
    for (case, r2_at, marker_at) in [
        ("the marker is newer", Some("2026-11-28T23:00:00Z"), Some("2026-11-29T04:14:00Z")),
        ("the same time", Some("2026-11-29T04:14:00Z"), Some("2026-11-29T04:14:00Z")),
        ("no time on the channel", None, Some("2026-11-28T23:00:00Z")),
        ("no time on the marker", Some("2026-11-29T04:14:00Z"), None),
        ("an unreadable time", Some("yesterday"), Some("2026-11-28T23:00:00Z")),
    ] {
        let peer = FakePeer::new(&format!("self-r2-newer-{}", case.replace(' ', "-")));
        let plan = ready_from_controller(&peer, &stamped(r2_at, marker_at)).await;
        assert_eq!(plan.picked.source, Source::Controller, "{case}: {:?}", plan.picked);
        assert_eq!(plan.commit, MARKER_COMMIT, "{case}");
    }

    // A newer channel without this host's build leaves the marker's build, not an error.
    let peer = FakePeer::new("self-r2-newer-no-target");
    let mut files = with_marker(Files::default(), "on", &markers);
    files.bodies.insert(
        channel_url(CHANNEL).unwrap(),
        channel_json(&[("cmux-tui-acpmux-sparc64-unknown-linux-musl", sha_of(&r2s).as_str())]),
    );
    let files = committed(files, &channel_url(CHANNEL).unwrap(), "2026-11-29T04:14:00Z");
    let files = committed(files, &marker_url(), "2026-11-28T23:00:00Z");
    let plan = ready_from_controller(&peer, &files).await;
    assert_eq!(plan.picked.source, Source::Controller, "{:?}", plan.picked);
}

/// 2026-11-29 10:46Z: R2 moved to cba2b29cf5 (09:00Z), the stalled marker still named
/// 2f4e03e499 (22:48Z the day before) with no `committed_at`, and every lane host kept its
/// 07:59Z build as `newerInstalled`. A marker with no time is judged by the installed build's
/// commit stamp: the R2 channel decides when it is newer than what the host runs.
#[tokio::test]
async fn a_marker_with_no_time_does_not_hide_an_r2_channel_newer_than_the_installed_build() {
    let r2s = fake_acpmux(NEW, Some(NEW));
    let markers = fake_acpmux(STALE, Some(STALE));
    let stamped = |at: &str| {
        let files = with_marker(serving(&r2s), "on", &markers);
        committed(files, &channel_url(CHANNEL).unwrap(), at)
    };
    const RUNS: &str = "7385a8b79 2026-11-29";
    // 2026-11-29T07:59:52Z
    let installed = format!("{}# acpmux-commit-time=1795939192;\n", fake_acpmux(RUNS, Some(RUNS)));

    let peer = FakePeer::new("self-marker-timeless-r2-newer");
    peer.write(".local/bin/acpmux", &installed);
    let plan = ready_from_controller(&peer, &stamped("2026-11-29T09:00:03Z")).await;
    assert_eq!(plan.picked.source, Source::R2, "{:?}", plan.picked);
    let why = plan.picked.marker_skipped.clone().unwrap_or_default();
    assert!(why.contains("names no commit time") && why.contains("installed build"), "{why}");
    assert_eq!((plan.commit.as_str(), plan.sha256.as_str()), (COMMIT, sha_of(&r2s).as_str()));
    drop(plan);

    // R2 older than the installed build, nothing installed, or an unstamped install: the
    // marker decides, as before (its build then meets the install step's newerInstalled rule).
    let cases: [(&str, Option<String>, &str); 3] = [
        ("r2-older", Some(installed.clone()), "2026-11-29T07:00:00Z"),
        ("nothing-installed", None, "2026-11-29T09:00:03Z"),
        ("unstamped", Some(fake_acpmux(RUNS, Some(RUNS))), "2026-11-29T09:00:03Z"),
    ];
    for (case, bin, at) in cases {
        let peer = FakePeer::new(&format!("self-marker-timeless-{case}"));
        if let Some(bin) = bin {
            peer.write(".local/bin/acpmux", &bin);
        }
        let plan = ready_from_controller(&peer, &stamped(at)).await;
        assert_eq!(plan.picked.source, Source::Controller, "{case}: {:?}", plan.picked);
        assert_eq!(plan.commit, MARKER_COMMIT, "{case}");
    }
}

#[tokio::test]
async fn an_r2_that_cannot_be_read_does_not_stop_the_controllers_marker() {
    let peer = FakePeer::new("self-marker-r2-down");
    let new = fake_acpmux(NEW, Some(NEW));
    // No R2 channel file: R2 answers 404, the controller serves the marker.
    let files = with_marker(Files::default(), "on", &new);
    let plan = ready_from_controller(&peer, &files).await;
    assert_eq!(plan.picked.source, Source::Controller);
    assert_eq!(plan.sha256, sha_of(&new));
    let up = apply(&peer, &plan, TARGET, true);
    assert_eq!((up.outcome, up.build.as_deref()), (Outcome::Updated, Some(NEW)), "{up:?}");
    drop(plan);

    // With the marker off too, the update fails and names both reasons.
    let files = with_marker(Files::default(), "off", &new);
    let err = match from_controller(&peer, &files).await {
        Err(e) => format!("{e:#}"),
        Ok(_) => panic!("an update with neither source went ahead"),
    };
    assert!(err.contains("channel") && err.contains("controller's marker"), "{err}");
}

#[tokio::test]
async fn a_marker_that_is_not_on_or_cannot_be_used_leaves_the_r2_channel_deciding() {
    let new = fake_acpmux(NEW, Some(NEW));
    let theirs = fake_acpmux(STALE, Some(STALE));
    let reported = with_marker(serving(&new), "report", &theirs);
    let mut absent = serving(&new);
    absent.bodies.remove(&marker_url());
    let mut unreadable = serving(&new);
    unreadable.bodies.insert(marker_url(), b"<html>bad gateway</html>".to_vec());
    let mut no_target = serving(&new);
    let sha = sha_of(&theirs);
    let other = marker_json("on", "riscv64gc-unknown-linux-musl", &sha);
    no_target.bodies.insert(marker_url(), other);
    let mut no_artifact = with_marker(serving(&new), "on", &theirs);
    no_artifact.bodies.remove(&artifact_url(&sha));
    let no_build = format!("no acpmux build for {TARGET}");
    let cases = [
        ("report", reported, "\"report\""),
        ("absent", absent, "404"),
        ("unreadable", unreadable, "not a marker"),
        ("no-target", no_target, no_build.as_str()),
        ("no-artifact", no_artifact, "asking the controller for the binary"),
    ];
    for (name, files, why) in cases {
        let peer = FakePeer::new(&format!("self-marker-{name}"));
        let plan = ready_from_controller(&peer, &files).await;
        assert_eq!(plan.picked.source, Source::R2, "{name}");
        let skipped = plan.picked.marker_skipped.clone().unwrap_or_default();
        assert!(skipped.contains(why), "{name}: {skipped}");
        assert_eq!((plan.commit.as_str(), plan.sha256.as_str()), (COMMIT, sha_of(&new).as_str()));
        let up = apply(&peer, &plan, TARGET, true);
        assert_eq!((up.outcome, up.build.as_deref()), (Outcome::Updated, Some(NEW)), "{name}");
        assert!(!files.asked().contains(&presigned(&sha)), "{name}: the marker's is not fetched");
    }

    // No controller configured: R2, saying so.
    let peer = FakePeer::new("self-marker-none");
    let plan = ready(&peer, &serving(&new)).await;
    assert_eq!(plan.picked.source, Source::R2);
    let skipped = plan.picked.marker_skipped.clone().unwrap_or_default();
    assert!(skipped.contains("no build controller"), "{skipped}");
}

#[tokio::test]
async fn a_marker_download_that_does_not_match_is_never_installed() {
    let peer = FakePeer::new("self-marker-bad-sha");
    let new = fake_acpmux(NEW, Some(NEW));
    let mut files = with_marker(serving(&fake_acpmux(STALE, Some(STALE))), "on", &new);
    files.bodies.insert(presigned(&sha_of(&new)), b"#!/bin/sh\necho tampered\n".to_vec());
    let why = match from_controller(&peer, &files).await {
        Err(e) => format!("{e:#}"),
        Ok(_) => panic!("the self-update went ahead"),
    };
    assert!(why.contains("sha256") && why.contains("not installed"), "{why}");
    assert!(why.contains("controller's marker"), "{why}");
    assert!(!peer.exists(&format!(".acpmux/update/{}", sha_of(&new))), "nothing is kept");
    assert!(!files.asked().contains(&binary_url()), "a mismatch does not fall back to R2");
    peer.assert_untouched(&fake_acpmux(OLD, Some(OLD)), OLD);
}
