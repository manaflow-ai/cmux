use super::*;

/// The words after `cloud start-chat`. `stdin` reads the prompt for `--prompt -`.
pub fn parse(
    words: &[String],
    stdin: impl FnOnce() -> Result<String, String>,
) -> Result<Parsed, UsageError> {
    let mut prompt = None;
    let mut agent = None;
    let mut model = None;
    let mut cwd = None;
    let mut from_folder = None;
    let mut environment = None;
    let mut provider = None;
    let (mut size, mut snapshot, mut team) = (None, None, None);
    let mut account = None;
    let mut connection = None;
    let mut name = None;
    let mut target = None;
    let mut wait = false;
    let mut make_room = false;
    let mut topic = None;
    let mut allow_large = false;
    let mut timings = false;
    let mut no_focus = false;
    let (mut chat_name, mut force) = (None, false);
    let mut timeout = DEFAULT_TIMEOUT;
    let mut timeout_given = false;
    let (mut effort, mut mode, mut no_folder) = (None, None, false);
    let (mut repo, mut reference) = (None, None);
    // The prompt came after `--`: text, so `-- -` is "-", not stdin.
    let mut literal = false;
    let mut index = 0;
    while index < words.len() {
        let Some(word) = words.get(index).map(String::as_str) else { break };
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word, None),
        };
        let mut value = || -> Result<String, UsageError> {
            if let Some(value) = inline.clone() {
                return Ok(value);
            }
            index += 1;
            words
                .get(index)
                .cloned()
                .ok_or_else(|| UsageError::new(format!("{flag} needs a value")))
        };
        match flag {
            "-h" | "--help" => return Ok(Parsed::Help),
            "--prompt" | "-p" => prompt = Some(value()?),
            "--agent" => agent = Some(value()?),
            "--model" => model = Some(value()?),
            "--effort" => effort = Some(setting_word("--effort", &value()?)?),
            "--mode" => mode = Some(setting_word("--mode", &value()?)?),
            "--no-folder" => no_folder = true,
            "--cwd" => cwd = Some(value()?),
            "--from-folder" => from_folder = Some(value()?),
            "--environment" => environment = Some(value()?),
            "--provider" => provider = Some(provider_word(&value()?)?),
            "--size" => size = Some(size_word(&value()?)?),
            "--snapshot" => snapshot = Some(option_id("--snapshot", &value()?)?),
            "--team" => team = Some(option_id("--team", &value()?)?),
            "--account" => account = Some(value()?),
            "--connection" => connection = Some(connection_word(value()?)?),
            "--name" => name = Some(value()?),
            "--chat-name" => chat_name = Some(value()?),
            "--force" => force = true,
            "--target" => target = Some(value()?),
            "--topic" => topic = Some(crate::chat_start::topic::address(&value()?)?),
            "--timeout" => {
                timeout = crate::chat_send::timeout_value(&value()?)?.min(MAX_TIMEOUT);
                timeout_given = true;
            }
            "--wait" => wait = true,
            "--make-room" => make_room = true,
            "--allow-large" => allow_large = true,
            "--timings" => timings = true,
            "--no-focus" => no_focus = true,
            "--repo" => repo = Some(value()?.trim().to_owned()),
            "--ref" => reference = Some(value()?.trim().to_owned()),
            "--no-wait" => wait = false,
            // `-- TEXT`: the prompt, read as text even when it starts with `-`.
            "--" if inline.is_none() => match words.get(index.saturating_add(1)..) {
                Some([text]) if prompt.is_none() => {
                    prompt = Some(text.clone());
                    literal = true;
                    break;
                }
                _ => return Err(UsageError::new("-- takes one prompt, in place of --prompt")),
            },
            _ => return Err(UsageError::new(format!("unexpected argument {word:?}"))),
        }
        index += 1;
    }
    let prompt = match prompt.as_deref() {
        Some("-") if !literal => {
            Some(stdin().map_err(|error| UsageError::new(format!("--prompt -: {error}")))?)
        }
        Some(text) => Some(text.to_owned()),
        None => None,
    };
    if prompt.as_deref().is_some_and(|text| text.trim().is_empty()) {
        return Err(UsageError::new("--prompt is empty"));
    }
    let agent = agent.unwrap_or_else(|| "claude".to_owned());
    // `--agent claude/claude-haiku-5-5` is the claude harness on that model, as `acp ensure -m` reads it.
    let (agent, model) = match agent.split_once('/') {
        Some(_) if model.is_some() => {
            return Err(UsageError::new(format!(
                "--agent {agent:?} names a model, and so does --model: give one"
            )));
        }
        Some((harness, named)) => (harness.to_owned(), Some(named.to_owned())),
        None => (agent, model),
    };
    let model = model.map(|word| model_word(&word)).transpose()?;
    if agent.is_empty()
        || !agent
            .chars()
            .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || "._-".contains(ch))
    {
        return Err(UsageError::new(format!(
            "--agent {agent:?}: a harness id such as claude or codex"
        )));
    }
    if let Some(dir) = &cwd
        && !dir.starts_with('/')
    {
        return Err(UsageError::new(format!("--cwd {dir}: an absolute folder on the machine")));
    }
    // `--no-folder`: the composer's No folder, said outright: a fresh folder of the chat's own on
    // the machine (`~/chats/<chat>`), nothing copied. It is also what neither folder flag means.
    if no_folder && (cwd.is_some() || from_folder.is_some()) {
        return Err(UsageError::new(NO_FOLDER_WITH_FOLDER));
    }
    let repo = repo_ask(repo, reference, cwd.is_some() || from_folder.is_some() || no_folder)?;
    let from_folder = from_folder.map(|dir| local_folder(&dir, cwd.is_some())).transpose()?;
    let environment = match environment.map(|word| word.trim().to_owned()) {
        Some(word) if word.is_empty() => return Err(UsageError::new("--environment is empty")),
        environment => environment,
    };
    if account.as_deref().is_some_and(|scope| !scope.starts_with("user:")) {
        return Err(UsageError::new("--account user:ID|team:ID or user:ID|personal"));
    }
    if environment.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--environment makes a new machine; not with --target, whose environment is set",
        ));
    }
    if provider.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--provider makes a new machine; not with --target, whose provider cannot be verified",
        ));
    }
    if size.is_some() && target.is_some() {
        return Err(UsageError::new(
            "--size makes a new machine; not with --target, whose size is set (cmux vm resize)",
        ));
    }
    if snapshot.is_some()
        && (target.is_some()
            || name.is_some()
            || environment.is_some()
            || provider.is_some()
            || size.is_some())
    {
        return Err(UsageError::new(
            "--snapshot makes a new machine from that snapshot, with its size and disk: not with \
             --target, --name, --environment, --provider or --size",
        ));
    }
    let chat_name = match chat_name.map(|word| word.trim().to_owned()) {
        Some(name) => {
            crate::host::acpmux_validate_session_name(&name)
                .map_err(|why| UsageError::new(format!("--chat-name {name:?}: {why}")))?;
            Some(ChatName { name, force })
        }
        None if force => {
            return Err(UsageError::new(
                "--force takes a chat name another chat holds: give it with --chat-name NAME",
            ));
        }
        None => None,
    };
    let machine = match (name, target) {
        (Some(_), Some(_)) => return Err(UsageError::new("give --name or --target, not both")),
        (Some(name), None) if name.trim().is_empty() => {
            return Err(UsageError::new("--name is empty"));
        }
        (Some(name), None) => Machine::Named(name.trim().to_owned()),
        (None, Some(target)) => {
            let id = crate::vm_words::bare_id(&target);
            if id.is_empty() {
                return Err(UsageError::new("--target vm:VM_ID"));
            }
            Machine::Target(id.to_owned())
        }
        (None, None) => Machine::New,
    };
    Ok(Parsed::Run(Box::new(Request {
        prompt,
        agent,
        model,
        effort,
        mode,
        cwd,
        from_folder,
        environment,
        provider,
        size,
        snapshot,
        team,
        account,
        connection,
        machine,
        wait,
        timeout,
        make_room,
        topic,
        bounded: timeout_given,
        until: None,
        allow_large,
        timings,
        no_focus,
        repo,
        chat_name,
    })))
}

/// Refused: `--no-folder` with a folder.
pub(super) use setting_words::{NO_FOLDER_WITH_FOLDER, connection_word, model_word, setting_word};
