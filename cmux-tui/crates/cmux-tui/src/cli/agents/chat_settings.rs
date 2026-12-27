use super::*;

fn set_chat_setting(
    global: &GlobalArgs,
    target: &str,
    action: &str,
    setting: &str,
    value: &str,
    apply: impl FnOnce(&str, Option<&std::path::Path>) -> Result<Value, String>,
    origin: &str,
) -> Result<Value, CallFailure> {
    let found = chat::scoped_chat(global, target)?;
    let chat = &found.id;
    chat::refuse_own_chat(chat, target)?;
    let answer = apply(chat, found.socket()).map_err(|error| {
        not_run("chat.unavailable", format!("cannot set {setting} for chat {chat}: {error}"))
    })?;
    let mut result = json!({"chat": chat, "response": answer});
    result.set(setting, json!(value));
    Ok(json!({
        "schema_version": 1,
        "action": action,
        "origin": origin,
        "result": result,
    }))
}

/// `chat set-model <chat> <model>` changes a live chat's model.
pub(in crate::cli) fn set_model(
    global: &GlobalArgs,
    target: &str,
    model: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_model",
        "model",
        model,
        |chat, socket| chat::acp::set_model(chat, model, socket),
        origin,
    )
}

/// `chat set-mode <chat> <mode>` changes a live chat's mode.
pub(in crate::cli) fn set_mode(
    global: &GlobalArgs,
    target: &str,
    mode: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_mode",
        "mode",
        mode,
        |chat, socket| chat::acp::set_mode(chat, mode, socket),
        origin,
    )
}

/// `chat set-effort <chat> <effort>` changes a live chat's effort config option.
pub(in crate::cli) fn set_effort(
    global: &GlobalArgs,
    target: &str,
    effort: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_effort",
        "effort",
        effort,
        |chat, socket| chat::acp::set_config_option(chat, "effort", effort, socket),
        origin,
    )
}

/// `chat set-config <chat> <config> <value>` changes a live ACP config option.
pub(in crate::cli) fn set_config(
    global: &GlobalArgs,
    target: &str,
    config: &str,
    value: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_config",
        config,
        value,
        |chat, socket| chat::acp::set_config_option(chat, config, value, socket),
        origin,
    )
}
