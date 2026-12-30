use super::*;

#[test]
fn reads_plain_quoted_and_block_values() {
    let plain = "---\nname: wrangler\ndescription: Deploy Workers.\n---\nbody\n";
    assert_eq!(name_and_description(plain), Some(("wrangler".into(), "Deploy Workers.".into())));
    let quoted = "---\nname: \"goal\"\ndescription: 'Make a goal: done-when'\n---\n";
    assert_eq!(
        name_and_description(quoted),
        Some(("goal".into(), "Make a goal: done-when".into()))
    );
    let folded = "---\nname: aws-auth\ndescription: >-\n  Adds user authentication\n  with Cognito.\n---\n# AWS\n";
    assert_eq!(
        name_and_description(folded),
        Some(("aws-auth".into(), "Adds user authentication with Cognito.".into()))
    );
    let literal = "---\r\nname: x\r\ndescription: |\r\n  one\r\n  two\r\n---\r\n";
    assert_eq!(parse(literal).unwrap().description.as_deref(), Some("one\ntwo"));
}

#[test]
fn body_follows_the_block() {
    assert_eq!(body("---\ndescription: d\n---\nDo it\nnow\n"), "Do it\nnow\n");
    assert_eq!(body("---\r\ndescription: d\r\n---\r\nDo it\r\n"), "Do it\r\n");
    assert_eq!(body("---\n---\nx"), "x");
    assert_eq!(body("no frontmatter"), "no frontmatter");
    assert_eq!(body("---\ndescription: d\n---"), "");
}

#[test]
fn missing_fields_and_flags() {
    let only = "---\ndescription: top cmd\ndisable-model-invocation: true\n---\nDo it\n";
    let front = parse(only).unwrap();
    assert_eq!(front.name, None);
    assert_eq!(front.description.as_deref(), Some("top cmd"));
    assert!(front.disable_model_invocation);
    assert_eq!(name_and_description(only), None);
    assert_eq!(parse("no frontmatter"), None);
    assert_eq!(parse("---\n- a list\n---\n"), None);
    assert_eq!(parse("---\n---\n"), Some(Frontmatter::default()));
    // A `---` that starts a longer word does not end the block.
    let dashes = "---\nname: a\ndescription: |\n  x\n  ---word\n---\n";
    assert_eq!(parse(dashes).unwrap().description.as_deref(), Some("x\n---word"));
}

#[test]
fn subagent_fields_take_a_tools_string_or_list() {
    let comma =
        "---\nname: r\ndescription: d\ntools: Read, Grep ,Bash\nmodel: sonnet\ncolor: blue\n---\n";
    let front = parse(comma).unwrap();
    assert_eq!(front.tools, ["Read", "Grep", "Bash"]);
    assert_eq!(front.model.as_deref(), Some("sonnet"));
    assert_eq!(front.color.as_deref(), Some("blue"));
    let list = "---\nname: r\ndescription: d\ntools:\n  - Read\n  - Edit\n---\n";
    assert_eq!(parse(list).unwrap().tools, ["Read", "Edit"]);
    assert!(parse("---\nname: r\n---\n").unwrap().tools.is_empty());
}

#[test]
fn fast_path_matches_yaml_loader_across_edge_cases() {
    let cases = [
        "---\nname: wrangler\ndescription: Deploy Workers.\ndisable-model-invocation: true\nmodel: sonnet\ncolor: blue\ntools: Read, Grep, Bash\n---\nbody\n",
        "---\nname: \"quoted-name\"\ndescription: 'Single: quoted value'\n---\n",
        "---\nname: escaped\ndescription: \"line1\\nline2\"\n---\n",
        "---\nname: fold\ndescription: >-\n  First line\n  second line\n---\n",
        "---\nname: fold-blank\ndescription: >\n  First para\n\n  Second para\n---\n",
        "---\nname: lit\ndescription: |\n  line one\n  line two\n---\n",
        "---\nname: lit-blank\ndescription: |-\n  line one\n\n  line three\n---\n",
        "---\nname: dup\nname: winner\ndescription: ok\n---\n",
        "---\nname: bool-case\ndisable-model-invocation: True\n---\n",
        "---\nname: null\ndescription: ~\n---\n",
        "---\nname: with-comment # inline\ndescription: has : colon\n---\n",
        "---\nname: unknown-keys\nextra: ignored\nversion: 2\ndescription: valid\n---\n",
        "---\nname: sub\ndescription: d\ntools:\n  - Read\n  - Edit\n  - Bash\n---\n",
        "---\nname: flow-tools\ndescription: d\ntools: [Read, Edit]\n---\n",
        "---\nname: multiline-plain\ndescription: first line\n  second line\n---\n",
        "---\n  # comment only\n---\n",
        "---\n- item1\n- item2\n---\n",
        "---\n---\n",
    ];
    for doc in cases {
        let (block, _) = split(doc).expect("valid fence");
        assert_eq!(parse(doc), parse_yaml(block), "parity mismatch for:\n{doc}");
    }
}

#[test]
fn fast_path_matches_yaml_for_unicode_whitespace_and_boolean_tools() {
    let cases = [
        "---\nname: skill-nbsp\u{00a0}\ndescription: \u{00a0}desc\u{00a0}\n---\n",
        "---\nname: agent\ntools:\n  - true\n  - false\n  - Read\u{00a0}\n  - Edit\n---\n",
        "---\nname: agent-2\ntools:\n  - \u{00a0}\n  - Read\n---\n",
    ];
    for doc in cases {
        let block = doc
            .strip_prefix("---\n")
            .and_then(|s| s.strip_suffix("---\n"))
            .expect("frontmatter block");
        let got = parse(doc);
        let want = parse_yaml(block);
        assert_eq!(got, want, "mismatch for {doc:?}");
    }
    let nbsp = parse("---\nname: skill-nbsp\u{00a0}\ndescription: ok\n---\n").expect("parsed");
    assert_eq!(nbsp.name.as_deref(), Some("skill-nbsp"));
    let bool_tools = parse("---\nname: a\ntools:\n  - true\n  - false\n  - Read\u{00a0}\n---\n")
        .expect("parsed");
    assert_eq!(bool_tools.tools, vec!["Read"]);
}
