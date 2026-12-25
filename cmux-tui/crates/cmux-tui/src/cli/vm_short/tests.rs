use serde_json::json;

use super::{
    Resolved, Short, app_list, cloud_words, confirmed, given_target, misuse, not_listed,
    not_loaded, parse, pausable, pause_all_misuse, pause_all_requested, resolve, restore_machine,
    table,
};

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

fn listed() -> serde_json::Value {
    json!({"account": {"signed_in": true}, "machines": [
        {"machine_id": "vm_a1", "title": "dev"},
        {"machine_id": "vm_b2", "title": "build"},
        {"machine_id": "vm_c3", "title": "twin"},
        {"machine_id": "vm_d4", "title": "twin"},
    ]})
}

#[test]
fn a_short_verb_takes_a_name_by_position() {
    let short = parse(&words(&["vm", "pause", "dev"])).unwrap();
    assert_eq!(
        short,
        Short {
            cloud_verb: "pause-machine",
            named: Some("dev".into()),
            targeted: false,
            tail: vec![],
            api_verb: true,
            command: vec![],
            stdin: super::super::vm_exec_input::StdinMode::Auto,
        }
    );
    let resize = parse(&words(&["vm", "resize", "--size", "large", "dev"])).unwrap();
    assert_eq!((resize.cloud_verb, resize.named.as_deref()), ("resize-machine", Some("dev")));
    assert_eq!(resize.tail, words(&["--size", "large"]));
    let rm = parse(&words(&["vm", "rm", "dev", "--confirm"])).unwrap();
    assert_eq!(rm.cloud_verb, "kill-machine");
    assert_eq!(cloud_words(&rm, Some("vm_a1")), words(&["--target", "machine:vm_a1", "--confirm"]));
    let targeted = parse(&words(&["vm", "status", "--target", "machine:vm_a1"])).unwrap();
    assert!(targeted.targeted && targeted.named.is_none());
    // `--target` and its value go to the app as typed, in both spellings.
    assert_eq!(cloud_words(&targeted, None), words(&["--target", "machine:vm_a1"]));
    let inline = parse(&words(&["vm", "pause", "--target=machine:vm_a1"])).unwrap();
    assert!(inline.targeted && inline.named.is_none());
    assert_eq!(cloud_words(&inline, None), words(&["--target=machine:vm_a1"]));
    // `cloud` is `vm`'s old name: the quick start's `cmux cloud pause dev` runs the same verb.
    let old = parse(&words(&["cloud", "pause", "dev"])).unwrap();
    assert_eq!((old.cloud_verb, old.named.as_deref()), ("pause-machine", Some("dev")));
    assert_eq!(parse(&words(&["cloud", "list-machines"])), None);
    assert_eq!(parse(&words(&["vm", "ls"])).unwrap().cloud_verb, "list-machines");
    // Not short verbs, help, two names, or another scope: the old paths run.
    assert_eq!(parse(&words(&["vm", "new"])), None);
    assert_eq!(parse(&words(&["vm", "list-machines"])), None);
    assert_eq!(parse(&words(&["vm", "pause", "--help"])), None);
    assert_eq!(parse(&words(&["vm", "pause", "a", "b"])), None);
    assert_eq!(parse(&words(&["machine", "pause", "dev"])), None);
}

#[test]
fn a_name_is_an_id_or_one_title_and_none_is_the_only_vm() {
    assert_eq!(resolve(Some("dev"), &listed()), Resolved::Id("vm_a1".into()));
    assert_eq!(resolve(Some("vm_b2"), &listed()), Resolved::Id("vm_b2".into()));
    assert_eq!(resolve(Some("machine:vm_b2"), &listed()), Resolved::Id("vm_b2".into()));
    let code = |resolved: Resolved| match resolved {
        Resolved::Refused(error) => {
            assert!(error["details"]["next"].as_str().is_some(), "{error}");
            error["code"].as_str().unwrap().to_owned()
        }
        other => panic!("{other:?}"),
    };
    assert_eq!(code(resolve(Some("twin"), &listed())), "cloud.ambiguous_machine");
    assert_eq!(code(resolve(Some("nope"), &listed())), "cloud.unknown_machine");
    // An id the app does not list goes to the VM API, as before.
    assert_eq!(resolve(Some("vm_zz"), &listed()), Resolved::VmApi);
    // No name: the only VM, else say which to name or how to make one.
    let one = json!({"machines": [{"machine_id": "vm_a1", "title": "dev"}]});
    assert_eq!(resolve(None, &one), Resolved::Id("vm_a1".into()));
    assert_eq!(code(resolve(None, &listed())), "cloud.which_machine");
    // Several VMs: the next step is a command that runs, not a placeholder.
    let Resolved::Refused(several) = resolve(None, &listed()) else { panic!("refused") };
    assert_eq!(several.pointer("/details/next"), Some(&json!("cmux vm ls")));
    assert_eq!(code(resolve(None, &json!({"machines": []}))), "cloud.no_machines");
}

/// #37470's review (d3d894e9 F1, F2): the VM API keeps what it alone can do. An option only it
/// reads takes its route; a verb it has goes there when the app lists no VMs of yours.
#[test]
fn the_vm_api_keeps_its_options_and_its_verbs_without_a_signed_in_app() {
    for typed in [
        &["vm", "ls", "--team", "t"][..],
        &["vm", "ls", "--limit=5"],
        &["vm", "pause", "dev", "--base-url", "https://x"],
        &["cloud", "rm", "--config=/c", "vm_a1"],
    ] {
        assert_eq!(parse(&words(typed)), None, "{typed:?}");
    }
    // After `--`, an option is the verb's text, not the VM API's.
    assert!(parse(&words(&["vm", "rename", "dev", "--", "--team"])).is_some());

    let pause = parse(&words(&["vm", "pause", "vm_abc"])).unwrap();
    let status = parse(&words(&["vm", "status", "dev"])).unwrap();
    assert!(pause.api_verb && !status.api_verb);
    let out = json!({"account": {"signed_in": false}, "machines": []});
    let gone = json!({"code": "app.unreachable", "message": "no app"});
    // With a VM API key, a verb the VM API has goes there when the app cannot list.
    assert_eq!(app_list(&pause, Ok(out.clone()), true), Err(None));
    assert_eq!(app_list(&pause, Err(gone.clone()), true), Err(None));
    let Err(Some(refused)) = app_list(&status, Ok(out.clone()), true) else { panic!("refused") };
    assert_eq!(refused.get("code"), Some(&json!("cloud.signed_out")));
    assert_eq!(app_list(&status, Err(gone.clone()), true), Err(Some(gone.clone())));
    assert_eq!(app_list(&pause, Ok(listed()), true), Ok(listed()));
    // With none, it says the app's own error (2026-12-06: "no API key" hid "Couldn't reach cmux Cloud").
    assert_eq!(app_list(&pause, Err(gone.clone()), false), Err(Some(gone)));
    let Err(Some(signed_out)) = app_list(&pause, Ok(out), false) else { panic!("signed out") };
    assert_eq!(signed_out.get("code"), Some(&json!("cloud.signed_out")));
    assert_eq!(app_list(&pause, Ok(listed()), false), Ok(listed()));
}

/// #37470's review at 4942a86a (F1): an app that has not loaded its VMs, or is still making
/// one, says to retry; it never says you have none, nor sends a `vm_…` id to the VM API.
#[test]
fn an_unloaded_list_or_a_vm_being_made_is_a_retry() {
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    for named in [None, Some("dev"), Some("vm_abc")] {
        let Resolved::Refused(error) = resolve(named, &unloaded) else { panic!("{named:?}") };
        assert_eq!(error.get("code"), Some(&json!("cloud.not_loaded")), "{named:?}");
        assert_eq!(error.get("retryable"), Some(&json!(true)));
    }
    let making =
        json!({"machines": [], "creating": [{"creation_id": "c-1", "status": "creating"}]});
    let Resolved::Refused(error) = resolve(None, &making) else { panic!("making") };
    assert_eq!(error.get("code"), Some(&json!("cloud.vm_starting")));
    assert_eq!(error.get("retryable"), Some(&json!(true)));
    let failed = json!({"machines": [], "creating": [{"creation_id": "c-1", "status": "failed"}]});
    let Resolved::Refused(error) = resolve(None, &failed) else { panic!("failed") };
    assert_eq!(error.get("code"), Some(&json!("cloud.no_machines")));
}

/// F2: `ls` lists every VM, so a name is a mistake, not a filter that is dropped.
#[test]
fn ls_takes_no_name_and_a_vm_is_named_one_way() {
    let ls = |typed: &[&str]| misuse(&parse(&words(typed)).unwrap());
    assert!(ls(&["vm", "ls", "typo"]).is_some());
    assert!(ls(&["vm", "pause", "dev", "--target", "machine:vm_a1"]).is_some());
    assert_eq!(ls(&["vm", "ls"]), None);
    assert_eq!(ls(&["vm", "ls", "--json"]), None);
    assert_eq!(ls(&["vm", "pause", "dev"]), None);
}

/// Leo, 2026-11-08: "how would I be able to shut it down?" `vm shutdown` is `vm pause`, with the
/// app and without it; `vm stop` stays the VM API's own verb.
#[test]
fn shutdown_is_pause() {
    let shutdown = parse(&words(&["vm", "shutdown", "dev"])).unwrap();
    let pause = parse(&words(&["vm", "pause", "dev"])).unwrap();
    assert_eq!(shutdown, pause);
    assert_eq!(parse(&words(&["cloud", "shutdown"])).unwrap().cloud_verb, "pause-machine");
    assert_eq!(parse(&words(&["vm", "stop", "dev"])), None);
}

/// Leo, 2026-11-10: "We need to keep cleaning up the cli commands so they're nice to type". `vm
/// exec dev -- uname -a` was `vm exec --target machine:vm_… --command 'uname -a'`: the VM by name,
/// the command as the words after it.
#[test]
fn exec_ssh_and_move_name_the_vm_by_position() {
    // The app's own form, `--arg command=…`, keeps its value.
    let legacy =
        parse(&words(&["vm", "exec", "--target", "vm:vm_a1", "--arg", "command=uname -a"]))
            .unwrap();
    assert!(legacy.targeted && legacy.command.is_empty());
    assert_eq!(
        cloud_words(&legacy, None),
        words(&["--target", "vm:vm_a1", "--arg", "command=uname -a"])
    );
    // `cloud move --target TAB --machine vm:ID`: the tab and the VM both reach the app.
    let mut moved = parse(&words(&["cloud", "move", "--target", "tab_1"])).unwrap();
    restore_machine(&mut moved, Some("vm:vm_a1".to_owned()));
    assert_eq!(
        cloud_words(&moved, None),
        words(&["--target", "tab_1", "--machine", "machine:vm_a1"])
    );
    let mut bare = parse(&words(&["vm", "move"])).unwrap();
    restore_machine(&mut bare, Some("vm:vm_a1".to_owned()));
    assert_eq!(bare.named.as_deref(), Some("vm_a1"));
    // A delete's flag value stays as typed: `--path -y` removes the file `-y`.
    assert_eq!(
        super::super::vm::yes_words("file-remove", &words(&["--path", "-y", "-y"])),
        words(&["--path", "-y", "--confirm"])
    );
    // `--yes` is a delete's yes, never another verb's value.
    let value = parse(&words(&["vm", "exec", "dev", "--arg", "-y"])).unwrap();
    assert_eq!(value.tail, words(&["--arg", "-y"]));
    assert_eq!(cloud_words(&value, Some("vm_a1"))[2..], words(&["--arg", "-y"])[..]);
    for typed in [
        &["vm", "exec", "dev", "--", "uname", "-a"][..],
        &["vm", "exec", "dev", "uname", "-a"],
        &["cloud", "exec", "dev", "--", "uname", "-a"],
    ] {
        let exec = parse(&words(typed)).unwrap();
        assert_eq!((exec.cloud_verb, exec.named.as_deref()), ("exec", Some("dev")), "{typed:?}");
        assert_eq!(
            cloud_words(&exec, Some("vm_a1")),
            words(&["--target", "machine:vm_a1", "--command", "uname -a"]),
            "{typed:?}"
        );
    }
    // The old form still runs as typed.
    let old =
        parse(&words(&["vm", "exec", "--target", "machine:vm_a1", "--command", "ls"])).unwrap();
    assert!(old.targeted && old.command.is_empty());
    assert_eq!(cloud_words(&old, None), words(&["--target", "machine:vm_a1", "--command", "ls"]));
    // A command's own flags after `--` are the command's.
    let flags = parse(&words(&["vm", "exec", "dev", "--", "ls", "--help"])).unwrap();
    assert_eq!(flags.command, words(&["ls", "--help"]));
    // Several words keep their argv: each is shell-quoted (`sh -c 'cat > f'`, not `sh -c cat > f`);
    // one word is a shell line as typed.
    let quoted = parse(&words(&["vm", "exec", "dev", "--", "sh", "-c", "cat > f"])).unwrap();
    assert_eq!(cloud_words(&quoted, Some("vm_a1"))[3], "sh -c 'cat > f'");
    let line = parse(&words(&["vm", "exec", "dev", "--", "ls | wc -l"])).unwrap();
    assert_eq!(cloud_words(&line, Some("vm_a1"))[3], "ls | wc -l");
    // `--stdin` / `--no-stdin` before the command are exec's; after `--` they are the command's.
    use super::super::vm_exec_input::StdinMode;
    let on = parse(&words(&["vm", "exec", "dev", "--stdin", "--", "cat"])).unwrap();
    assert_eq!((on.stdin, on.tail.is_empty()), (StdinMode::On, true));
    let off = parse(&words(&["vm", "exec", "--no-stdin", "dev", "cat"])).unwrap();
    assert_eq!((off.stdin, off.named.as_deref()), (StdinMode::Off, Some("dev")));
    let theirs = parse(&words(&["vm", "exec", "dev", "--", "tool", "--stdin"])).unwrap();
    assert_eq!((theirs.stdin, theirs.command), (StdinMode::Auto, words(&["tool", "--stdin"])));
    assert_eq!(
        given_target(&words(&["--target", "machine:vm_a1"])).as_deref(),
        Some("machine:vm_a1")
    );
    assert_eq!(given_target(&words(&["--target=machine:vm_b2"])).as_deref(), Some("machine:vm_b2"));

    let ssh = parse(&words(&["vm", "ssh", "dev"])).unwrap();
    assert_eq!(cloud_words(&ssh, Some("vm_a1")), words(&["--target", "machine:vm_a1"]));
    // `move` names its VM with the app's `--machine`.
    let mv = parse(&words(&["vm", "move", "dev", "--path", "/src"])).unwrap();
    assert_eq!(
        cloud_words(&mv, Some("vm_a1")),
        words(&["--machine", "machine:vm_a1", "--path", "/src"])
    );
    assert!(parse(&words(&["vm", "move"])).unwrap().named.is_none());
}

/// `vm rm dev --yes` (or `-y`) is the app's `--confirm`; the old `--confirm` still counts as yes.
#[test]
fn rm_says_yes_with_yes() {
    for (typed, yes) in [
        (&["vm", "rm", "dev", "--yes"][..], true),
        (&["vm", "rm", "dev", "-y"], true),
        (&["vm", "rm", "dev", "--confirm"], true),
        (&["vm", "rm", "dev"], false),
    ] {
        let rm = parse(&words(typed)).unwrap();
        assert_eq!(confirmed(&rm), yes, "{typed:?}");
        if yes {
            assert_eq!(
                cloud_words(&rm, Some("vm_a1")),
                words(&["--target", "machine:vm_a1", "--confirm"]),
                "{typed:?}"
            );
        }
    }
}

/// `vm ls` for a person: a table, name first, never the app's key/value dump with the VMs as one
/// JSON line.
#[test]
fn ls_prints_a_table() {
    let listed = json!({"machines": [
        {"machine_id": "vm_a1", "title": "dev", "status": "running",
         "created_at": "2026-11-05T06:20:17Z",
         "disk": {"label": "13.2 / 20 GB", "segments": [
             {"kind": "system", "gb": 5.3}, {"kind": "project", "gb": 6.2},
             {"kind": "caches", "gb": 1.7}, {"kind": "free", "gb": 6.8}]}},
        {"machine_id": "vm_b2", "title": "", "status": "paused", "created_at": "2026-11-09T01:02:03Z"},
        {"machine_id": "vm_c3", "title": "evil\u{1b}]52;c;aGk=\u{7}", "status": "running",
         "created_at": "2026-11-09T01:02:03Z"},
    ], "creating": [{"name": "new-one", "status": "creating"}]});
    let text = table(&listed);
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(
        lines[0].split_whitespace().collect::<Vec<_>>(),
        ["NAME", "ID", "STATUS", "CREATED", "DISK"]
    );
    assert_eq!(
        lines[1].split_whitespace().collect::<Vec<_>>(),
        [
            "dev",
            "vm:vm_a1",
            "running",
            "2026-11-05",
            "13.2",
            "/",
            "20",
            "GB",
            "system",
            "5.3",
            "project",
            "6.2",
            "caches",
            "1.7"
        ]
    );
    assert_eq!(
        lines[2].split_whitespace().collect::<Vec<_>>(),
        ["-", "vm:vm_b2", "paused", "2026-11-09", "-"]
    );
    assert!(!lines[3].contains('\u{1b}') && !lines[3].contains('\u{7}'), "{:?}", lines[3]);
    assert_eq!(
        lines[4].split_whitespace().collect::<Vec<_>>(),
        ["new-one", "-", "creating", "-", "-"]
    );
    assert!(table(&json!({"machines": []})).contains("cmux vm new"));
    // Still loading is not "no VMs".
    let loading = table(&json!({"loaded": false, "machines": []}));
    assert!(loading.contains("not loaded") && !loading.contains("cmux vm new"), "{loading}");
}

/// `vm rename OLD NEW` renames: the second word is the new name (`--name NEW`), not an unknown
/// action whose error was only `usage: cmux cloud <action>`. A third word is still refused.
#[test]
fn rename_takes_the_new_name_after_the_vm() {
    let rename = parse(&words(&["vm", "rename", "vm_a1", "api-dev"])).unwrap();
    assert_eq!((rename.cloud_verb, rename.named.as_deref()), ("rename-machine", Some("vm_a1")));
    assert_eq!(
        cloud_words(&rename, Some("vm_a1")),
        words(&["--target", "machine:vm_a1", "--name", "api-dev"])
    );
    let flagged = parse(&words(&["vm", "rename", "dev", "--name", "api"])).unwrap();
    assert_eq!(flagged.tail, words(&["--name", "api"]));
    assert_eq!(parse(&words(&["vm", "rename", "dev", "--name", "api", "extra"])), None);
    assert_eq!(parse(&words(&["vm", "rename", "dev", "a", "b"])), None);
}

/// `vm status <a deleted vm_… id>` says no VM of yours has that id, with the id as typed (never
/// a generic usage line, never respelled).
#[test]
fn an_unlisted_vm_id_for_an_app_verb_is_named_verbatim() {
    assert_eq!(resolve(Some("vm_a7b3c9d0"), &listed()), Resolved::VmApi);
    let error = not_listed("vm_a7b3c9d0");
    assert_eq!(error["code"], "cloud.unknown_machine");
    let message = error["message"].as_str().unwrap_or_default();
    assert!(message.contains("vm_a7b3c9d0"), "{message}");
    assert!(message.contains("cmux vm ls"), "{message}");
    let respelled = crate::cli::vm_words::respell_value(&error);
    assert!(
        respelled["message"].as_str().unwrap_or_default().contains("vm_a7b3c9d0"),
        "{respelled}"
    );
}

/// ask-b97d36a28a: `vm pause --all` pauses only the running VMs, by id, with their names.
#[test]
fn pause_all_picks_the_running_vms() {
    let listed = json!({"machines": [
        {"machine_id": "vm_a1", "title": "dev", "status": "running"},
        {"machine_id": "vm_b2", "title": "build", "status": "paused"},
        {"machine_id": "vm_c3", "status": "running"},
        {"machine_id": "vm_d4", "title": "broken", "status": "failed"},
    ], "creating": [{"name": "new", "status": "creating"}]});
    assert_eq!(
        pausable(&listed),
        vec![("vm_a1".to_owned(), "dev".to_owned()), ("vm_c3".to_owned(), "vm:vm_c3".to_owned())]
    );
    assert!(pausable(&json!({"machines": []})).is_empty());
    let short = parse(&words(&["vm", "pause", "--all"])).expect("pause --all parses");
    assert_eq!(short.cloud_verb, "pause-machine");
    assert!(short.named.is_none() && short.tail == words(&["--all"]));
}

/// Greptile P1 on #52473: an app that has not loaded its VMs lists none; `vm pause --all` must
/// refuse with a retry, never print "No running Cloud VMs to pause." and exit 0.
#[test]
fn pause_all_on_an_unloaded_list_is_a_retry_not_a_success() {
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    let error = not_loaded(&unloaded).expect("an unloaded list is refused");
    assert_eq!(error.get("code"), Some(&json!("cloud.not_loaded")));
    assert!(not_loaded(&json!({"loaded": true, "machines": []})).is_none());
    assert!(not_loaded(&json!({"machines": []})).is_none());
}

/// Review F1 on #52664: with no app, `pause --all` must not fall through to the VM API, which
/// has no `--all`; `run_if_requested` refuses it when `pause_all_requested` holds.
#[test]
fn pause_all_is_recognised_for_pause_and_shutdown_only() {
    for verb in ["pause", "shutdown"] {
        let short = parse(&words(&["vm", verb, "--all"])).expect("parses");
        assert!(pause_all_requested(&short), "{verb}");
        assert!(short.api_verb, "{verb} would otherwise go to the VM API");
    }
    let one = parse(&words(&["vm", "pause", "dev"])).expect("parses");
    assert!(!pause_all_requested(&one));
}

/// Review F2 on #48221: `vm pause --all --minutes 15` was a silent mass pause; it is refused.
#[test]
fn pause_all_refuses_other_words() {
    let check = |typed: &[&str]| pause_all_misuse(&parse(&words(typed)).unwrap());
    assert_eq!(check(&["vm", "pause", "--all"]), None);
    assert_eq!(check(&["vm", "shutdown", "--all"]), None);
    let refused = check(&["vm", "pause", "--all", "--minutes", "15"]).expect("refused");
    assert!(refused.contains("--minutes"), "{refused}");
    assert_eq!(check(&["vm", "pause", "box"]), None);
}

/// Lifecycle p4 R2: a VM named while it is being made is a retry, and one whose create failed
/// says why; neither reads as "no Cloud VM of yours has the name".
#[test]
fn a_vm_named_while_it_is_made_is_a_retry_and_a_failed_one_says_why() {
    let making = json!({"machines": [{"machine_id": "vm_a1", "title": "old"}],
        "creating": [{"creation_id": "c-1", "name": "dev", "status": "creating"}]});
    let Resolved::Refused(error) = resolve(Some("dev"), &making) else { panic!("making") };
    assert_eq!(error["code"], "cloud.vm_starting");
    assert_eq!(error["retryable"], true);
    assert!(error["message"].as_str().unwrap().contains("dev"));
    let failed = json!({"machines": [], "creating": [
        {"creation_id": "c-1", "name": "dev", "status": "failed", "reason": "plan limit reached"}]});
    let Resolved::Refused(error) = resolve(Some("dev"), &failed) else { panic!("failed") };
    assert_eq!(error["code"], "cloud.create_failed");
    assert_eq!(error["retryable"], false);
    assert!(error["message"].as_str().unwrap().contains("plan limit reached"), "{error}");
    assert_eq!(error["details"]["next"], "cmux vm new");
    // A listed VM of the same name wins; another name is still unknown.
    let both = json!({"machines": [{"machine_id": "vm_a1", "title": "dev"}],
        "creating": [{"creation_id": "c-1", "name": "dev", "status": "creating"}]});
    assert!(matches!(resolve(Some("dev"), &both), Resolved::Id(id) if id == "vm_a1"));
    let Resolved::Refused(error) = resolve(Some("nope"), &making) else { panic!("nope") };
    assert_eq!(error["code"], "cloud.unknown_machine");
}

/// Lifecycle p4 R3: `vm ls` says why a change or a create failed, under the table.
#[test]
fn ls_says_why_a_vm_failed() {
    let listed = json!({"machines": [
        {"machine_id": "vm_a1", "title": "dev", "status": "running",
         "error": {"code": "cloud.provider", "message": "pause did not land"}},
        {"machine_id": "vm_b2", "title": "", "status": "paused",
         "pending_error": {"code": "cloud.quota.exceeded", "message": "your plan allows 2 running VMs"}},
        {"machine_id": "vm_c3", "title": "ok", "status": "running"},
    ], "creating": [{"name": "big", "status": "failed", "reason": "no capacity\u{1b}[2J"}]});
    let text = table(&listed);
    assert!(text.contains("dev: last change failed: pause did not land"), "{text}");
    assert!(text.contains("vm:vm_b2: your plan allows 2 running VMs"), "{text}");
    assert!(text.contains("big: create failed: no capacity"), "{text}");
    assert!(!text.contains('\u{1b}'), "{text:?}");
    assert!(!text.contains("ok:"), "{text}");
    let clean =
        table(&json!({"machines": [{"machine_id": "vm_c3", "title": "ok", "status": "running"}]}));
    assert_eq!(clean.lines().count(), 2, "{clean}");
}

#[test]
fn the_table_names_the_team_only_when_the_vms_are_in_more_than_one() {
    let ours = json!({"title": "api", "machine_id": "a1", "status": "running", "owner": "team",
                      "team": "Acme\u{1b}[2J", "team_id": "team_1"});
    let mine = json!({"title": "dev", "machine_id": "b2", "status": "paused", "owner": "personal"});
    let table =
        |rows: Vec<serde_json::Value>| super::table(&json!({"loaded": true, "machines": rows}));
    for rows in [vec![mine.clone()], vec![ours.clone()], vec![ours.clone(), ours.clone()]] {
        assert!(!table(rows).contains("TEAM"));
    }
    let both = table(vec![ours, mine]);
    let words: Vec<Vec<&str>> =
        both.lines().map(|line| line.split_whitespace().collect()).collect();
    assert_eq!(words[0], ["NAME", "ID", "TEAM", "STATUS", "CREATED", "DISK"]);
    assert!(words[1][2].starts_with("Acme") && !both.contains('\u{1b}'));
    assert_eq!(words[2], ["dev", "vm:b2", "personal", "paused", "-", "-"]);
}

#[test]
fn status_is_a_line_per_fact_and_leaves_out_what_is_not_known() {
    let listed = json!({"machines": [{"machine_id": "b2", "title": "api", "team": "Acme"}]});
    let answer = json!({"machine_id": "b2", "title": "api\u{1b}[2J", "state": "paused",
                        "status": "paused", "desktop": false, "disk": {"label": "13.2 / 20 GB"},
                        "error": {"code": "x", "message": "The provider did not answer."}});
    let text = super::status::status_lines(&answer, &listed, 0);
    assert!(!text.contains('\u{1b}'), "{text}");
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 6, "{text}");
    assert_eq!(lines[1], "ID                  vm:b2");
    assert_eq!(lines[2], "Team                Acme");
    assert_eq!(lines[3], "State               paused");
    assert_eq!(lines[4], "Disk                13.2 / 20 GB");
    assert_eq!(lines[5], "Last change failed  The provider did not answer.");
    let mine = json!({"machine_id": "a1", "title": "dev", "state": "running"});
    assert_eq!(
        super::status::status_lines(&mine, &listed, 0),
        "Name   dev\nID     vm:a1\nState  running\n"
    );
}

#[test]
fn status_says_why_a_vm_is_awake() {
    let now = 1_766_700_000;
    let why = |reasons: &[&str], until: Option<i64>| {
        let answer = json!({"title": "dev", "awake": {"reasons": reasons, "decided_at": 1,
                            "until": until.map(|seconds| (now + seconds) * 1000)}});
        let text = super::status::status_lines(&answer, &json!({}), now);
        text.lines().nth(1).map(|line| line.trim_start_matches("Awake").trim().to_owned())
    };
    let clock = |seconds: i64| crate::cli::stale_app::local_clock(now + seconds).unwrap();
    assert_eq!(why(&["exec", "workload"], None).unwrap(), "a program is running");
    assert_eq!(
        why(&["post_chat"], Some(600)).unwrap(),
        format!("until {} (a chat just ended)", clock(600))
    );
    let days = why(&["keep_warm"], Some(2 * 86_400)).unwrap();
    assert!(days.contains(&clock(2 * 86_400)), "{days}");
    assert_eq!(days.matches('-').count(), 2, "a day away names the day: {days}");
    assert_eq!(why(&["recent"], Some(-5)).unwrap(), "it was used a moment ago");
    let unknown = why(&["a_new_word\u{1b}[2J"], None).unwrap();
    assert!(unknown.starts_with("a_new_word") && !unknown.contains('\u{1b}'), "{unknown}");
    assert_eq!(why(&[], None), None);
    let line = |answer: serde_json::Value| super::status::status_lines(&answer, &json!({}), now);
    assert_eq!(line(json!({"title": "dev", "awake": null})), "Name   dev\nAwake  not known\n");
    assert_eq!(line(json!({"title": "dev"})), "Name  dev\n");
}

#[test]
fn a_teammates_vm_is_not_paused_with_yours_and_a_delete_says_whose_it_is() {
    let row = |id: &str, by: Option<&str>| {
        json!({"machine_id": id, "title": id, "status": "running", "created_by": by,
               "disk": {"segments": [{"kind": "system", "gb": 5.0}, {"kind": "project", "gb": 6.2}]}})
    };
    let listed = json!({"account": {"user": "user_me"}, "machines": [
        row("mine", Some("user_me")), row("theirs", Some("user_other")), row("unsaid", None)]});
    let paused: Vec<String> = pausable(&listed).into_iter().map(|(id, _)| id).collect();
    assert_eq!(paused, ["mine", "unsaid"]);
    let question = |at: usize| super::delete_question("dev", listed["machines"].get(at), &listed);
    let mine = "Delete dev and everything on it (6.2 GB of project files)?";
    assert_eq!(question(0), mine);
    assert_eq!(question(1), format!("Someone else made this VM. {mine}"));
    assert_eq!(question(9), "Delete dev and everything on it?");
}
