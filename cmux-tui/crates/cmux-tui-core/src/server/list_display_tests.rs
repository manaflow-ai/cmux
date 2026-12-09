//! `list-display-open` on the real daemon: a phone that takes S's pages and the Mac's deltas in
//! any order ends on the Mac's list, draws only an exact prefix of it on the way, and a
//! reconnect gets the deltas it missed or `too_old`.

use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use cmux_mobile_workspaces_list::paged::PagedList;

fn open_mux(name: &str) -> (Arc<Mux>, PathBuf) {
    let root = std::env::temp_dir().join(format!(
        "cmux-list-display-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(&root, "list-display").unwrap();
    let mux = Mux::from_workspace_registry(
        "list-display".to_string(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap();
    (mux, root)
}

fn request(presentation: Presentation) -> OpenRequest {
    OpenRequest {
        presentation,
        mac: Some("mac-a".into()),
        folds: Folds::default(),
        other_sections_shown: false,
        resume: None,
        // A few rows a page, so most rows land late.
        first_bytes: Some(1),
    }
}

fn ids(entries: &[DisplayEntry]) -> Vec<String> {
    entries.iter().map(DisplayEntry::id).collect()
}

fn workspaces(mux: &Mux) -> Vec<u64> {
    mux.with_state(|state| state.workspaces.iter().map(|ws| ws.id).collect())
}

#[test]
fn a_phone_ends_on_the_macs_list_through_pages_and_deltas_in_any_order() {
    let (mux, root) = open_mux("converge");
    for index in 0..40 {
        mux.new_workspace(Some(format!("Workspace {index}")), Some((80, 24))).unwrap();
    }
    let client = mux.local_test_client(0);
    for presentation in [Presentation::Sidebar, Presentation::NeedsYou] {
        let (channel, opening) = Channel::open(&mux, client, request(presentation)).unwrap();
        let Opening::Fresh { opened, too_old: false } = opening else { panic!("not a fresh open") };
        let mut phone = PagedList::open(opened);
        let mut step = 0usize;
        loop {
            step += 1;
            let ws = workspaces(&mux);
            match step % 4 {
                0 => {
                    mux.rename_workspace(ws[step % ws.len()], format!("Renamed {step}"));
                }
                1 if step < 30 => {
                    mux.new_workspace(Some(format!("New {step}")), Some((80, 24))).unwrap();
                }
                2 if step < 30 => {
                    mux.close_workspace(ws[(step * 7) % ws.len()]);
                }
                _ => {}
            }
            let mut channel = channel.lock().unwrap();
            if step % 2 == 0
                && let Some(delta) = channel.advance(&mux).unwrap()
            {
                phone.add_delta(delta).unwrap();
                // Drawn: exactly the Mac's list's prefix as of this delta.
                let (now, _) = display_now(&mux, client, &request(presentation)).unwrap();
                let visible: Vec<DisplayEntry> = phone.visible().into_iter().cloned().collect();
                assert_eq!(
                    visible[..],
                    now[..visible.len()],
                    "the drawn rows are the Mac's prefix"
                );
            } else if let Some(page) = channel.next_page() {
                let before = ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>());
                phone.add_page(page).unwrap();
                let after = ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>());
                assert!(after.starts_with(&before), "a page moved a drawn row");
            } else if step > 40 {
                break;
            }
        }
        let mut channel = channel.lock().unwrap();
        if let Some(delta) = channel.advance(&mux).unwrap() {
            phone.add_delta(delta).unwrap();
        }
        assert!(phone.is_whole());
        let (now, rows) = display_now(&mux, client, &request(presentation)).unwrap();
        let visible: Vec<DisplayEntry> = phone.visible().into_iter().cloned().collect();
        assert_eq!(ids(&visible), ids(&now), "the phone's list is the Mac's, row by row");
        for (id, row) in &rows {
            assert_eq!(phone.row(id), Some(row), "row {id}");
        }
    }
    mux.shutdown();
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn a_resume_gets_the_deltas_it_missed_or_too_old() {
    let (mux, root) = open_mux("resume");
    for index in 0..5 {
        mux.new_workspace(Some(format!("Workspace {index}")), Some((80, 24))).unwrap();
    }
    let client = mux.local_test_client(0);
    let (channel, opening) = Channel::open(&mux, client, request(Presentation::Sidebar)).unwrap();
    let Opening::Fresh { opened, .. } = opening else { panic!("not a fresh open") };
    let snapshot = opened.snapshot.clone();
    let mut phone = PagedList::open(opened);
    while let Some(page) = channel.lock().unwrap().next_page() {
        phone.add_page(page).unwrap();
    }
    // The phone takes seq 1, misses seq 2, and is away for a third change.
    let ws = workspaces(&mux);
    mux.rename_workspace(ws[0], "One".into());
    phone.add_delta(channel.lock().unwrap().advance(&mux).unwrap().unwrap()).unwrap();
    mux.rename_workspace(ws[1], "Two".into());
    let _missed = channel.lock().unwrap().advance(&mux).unwrap().unwrap();
    channel.lock().unwrap().close();
    mux.new_workspace(Some("Three".into()), Some((80, 24))).unwrap();
    let mut resume = request(Presentation::Sidebar);
    resume.resume = Some(Resume { snapshot: snapshot.clone(), seq: phone.seq() });
    let (_, opening) = Channel::open(&mux, client, resume).unwrap();
    let Opening::Resumed { snapshot: again, deltas } = opening else { panic!("not resumed") };
    assert_eq!(again, snapshot);
    assert_eq!(deltas.iter().map(|d| d.seq).collect::<Vec<_>>(), [2, 3]);
    for delta in deltas {
        phone.add_delta(delta).unwrap();
    }
    let (now, _) = display_now(&mux, client, &request(Presentation::Sidebar)).unwrap();
    assert_eq!(ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>()), ids(&now));

    // A seq the log never held, and a snapshot no channel holds: too old, a fresh open.
    for (snapshot, seq) in [(snapshot.clone(), 99), ("gone".to_string(), 0)] {
        let mut resume = request(Presentation::Sidebar);
        resume.resume = Some(Resume { snapshot, seq });
        let (_, opening) = Channel::open(&mux, client, resume).unwrap();
        assert!(matches!(opening, Opening::Fresh { too_old: true, .. }));
    }
    mux.shutdown();
    let _ = std::fs::remove_dir_all(root);
}
