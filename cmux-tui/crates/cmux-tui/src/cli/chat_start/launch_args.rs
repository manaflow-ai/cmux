//! Build the arguments that carry a chat's model and privacy choice to its launcher.

use super::{Start, UsageError, topic};

/// [`super::new_args`] with `prompt` as the prompt's text.
pub(super) fn new_words(start: &Start, prompt: Option<String>) -> Result<Vec<String>, UsageError> {
    if start.force {
        return Err(UsageError::new(
            "--force is a Cloud chat's: a name another chat on its VM holds takes NAME-2 to NAME-9 \
             there; a chat here is started with --name as it is",
        ));
    }
    let mut words = Vec::new();
    for (flag, value) in [
        ("--harness", &start.agent),
        ("--model", &start.model),
        ("--effort", &start.effort),
        ("--mode", &start.mode),
        ("--cwd", &start.cwd),
        ("--name", &start.name),
    ] {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    append_inference(&mut words, start);
    // Inline, so a path that starts with `-` stays a path.
    words.extend(start.attach.iter().map(|file| format!("--attach={file}")));
    topic::role_words(&mut words, start.topic.as_deref());
    if let Some(prompt) = prompt {
        words.extend(["--".to_owned(), prompt]);
    }
    Ok(words)
}

/// A joined start names the harness and model as one acpmux target. Only a direct peer
/// can carry an explicit inference mode. The caller rejects it on the hub before launch.
pub(super) fn joined_model(words: &mut Vec<String>, start: &Start) {
    let harness = match (&start.agent, &start.model) {
        (Some(agent), Some(model)) => Some(format!("{agent}/{model}")),
        (Some(agent), None) => Some(agent.clone()),
        (None, Some(model)) => Some(format!("claude/{model}")),
        (None, None) => None,
    };
    if let Some(harness) = harness {
        words.extend(["-m".to_owned(), harness]);
    }
    append_inference(words, start);
}

fn append_inference(words: &mut Vec<String>, start: &Start) {
    if let Some(mode) = start.inference_mode {
        words.extend(["--inference-mode".to_owned(), mode.as_str().to_owned()]);
    }
}
