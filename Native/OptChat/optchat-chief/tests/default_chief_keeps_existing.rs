//! Issue 73987: only a new Chief gets the default. A Chief that already has a
//! person's profile, instructions, a skill they took over (or a same-named
//! skill of their own) and memory files keeps every one of them byte for byte
//! when this build starts and writes its defaults; the defaults land only
//! where nothing was.

use optchat_chief::{prompt, skills};

#[test]
fn a_new_chief_home_gets_the_default_profile_and_every_shipped_skill() {
    let dir = tempfile::tempdir().unwrap();
    let person = dir.path().join("optchat/person.md");
    std::fs::create_dir_all(person.parent().unwrap()).unwrap();
    let text = prompt::person_profile(&person).expect("a profile");
    assert_eq!(text, prompt::DEFAULT_PERSON);
    assert_eq!(
        std::fs::read_to_string(&person).unwrap(),
        prompt::DEFAULT_PERSON
    );
    let shared = dir.path().join("skills");
    let written = skills::install_builtin(&shared).unwrap();
    for &(name, _) in skills::BUILTIN.iter() {
        assert!(written.contains(&name.to_owned()), "{name} not written");
    }
    assert!(written.contains(&"cmux-settings".to_owned()));
}

#[test]
fn an_existing_chief_keeps_its_profile_instructions_skills_and_memory() {
    let dir = tempfile::tempdir().unwrap();
    let optchat = dir.path().join("optchat");
    std::fs::create_dir_all(optchat.join("loops")).unwrap();
    let person = optchat.join("person.md");
    let instructions = optchat.join("AGENTS.md");
    let loop_file = optchat.join("loops/billing.md");
    let mine =
        "# Me\n\n- File a GitHub issue before every agent I send.\n- Never touch my theme.\n";
    let rules = "Reply in French.\n";
    let open_loop = "Follow up on billing PR friday.\n";
    std::fs::write(&person, mine).unwrap();
    std::fs::write(&instructions, rules).unwrap();
    std::fs::write(&loop_file, open_loop).unwrap();

    // A shipped skill the person edited (marker dropped) and a skill of their
    // own with a shipped name: both stay theirs.
    let shared = dir.path().join("skills");
    let edited = shared.join("send-agents/SKILL.md");
    std::fs::create_dir_all(edited.parent().unwrap()).unwrap();
    let edited_text = "---\nname: send-agents\ndescription: my own way to send agents, issue first\n---\n\nFile an issue, then send.\n";
    std::fs::write(&edited, edited_text).unwrap();
    let own = shared.join("cmux-settings/SKILL.md");
    std::fs::create_dir_all(own.parent().unwrap()).unwrap();
    let own_text =
        "---\nname: cmux-settings\ndescription: my settings notes\n---\n\nAsk me first.\n";
    std::fs::write(&own, own_text).unwrap();

    // What a start of this build does with a Chief home.
    let text = prompt::chief_instructions(&person, &instructions).expect("instructions");
    let written = skills::install_builtin(&shared).unwrap();

    assert!(
        text.contains("File a GitHub issue before every agent I send."),
        "{text}"
    );
    assert!(text.contains("Reply in French."), "{text}");
    assert!(!text.contains(prompt::DEFAULT_PERSON.trim()), "{text}");
    assert_eq!(std::fs::read_to_string(&person).unwrap(), mine);
    assert_eq!(std::fs::read_to_string(&instructions).unwrap(), rules);
    assert_eq!(std::fs::read_to_string(&loop_file).unwrap(), open_loop);
    assert_eq!(std::fs::read_to_string(&edited).unwrap(), edited_text);
    assert_eq!(std::fs::read_to_string(&own).unwrap(), own_text);
    assert!(!written.contains(&"send-agents".to_owned()), "{written:?}");
    assert!(
        !written.contains(&"cmux-settings".to_owned()),
        "{written:?}"
    );
    // The skills they had not touched still arrive.
    assert!(written.contains(&"whats-new".to_owned()), "{written:?}");
}

#[test]
fn an_emptied_profile_stays_empty() {
    let dir = tempfile::tempdir().unwrap();
    let person = dir.path().join("person.md");
    std::fs::write(&person, "").unwrap();
    assert_eq!(prompt::person_profile(&person), None);
    assert_eq!(std::fs::read_to_string(&person).unwrap(), "");
}
