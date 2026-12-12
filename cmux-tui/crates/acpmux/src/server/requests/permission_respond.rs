//! `_acpmux/permission_respond`: an answer to one of a chat's permission asks, by its option or a
//! notification's one-tap choice (`hub/ask_choices.rs`), through the one answer path and its
//! checks (`Hub::respond_permission_annotated`).

use super::*;

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    let pid = str_param(params, "permissionId")
        .ok_or_else(|| RpcError::invalid_params("permissionId is required"))?;
    let option = str_param(params, "optionId").map(str::to_owned);
    let answers = params.get("answers").cloned();
    let annotations = params.get("annotations").filter(|v| !v.is_null()).cloned();
    let answered_by = crate::hub::person::answered_by(params)?;
    let control = super::super::remote_guard::control_of(conn.origin, conn.auth, params);
    // Who answers, for the person rule under the prompt's lock
    // (`hub/person.rs`): an allow that is not the person's counts
    // only on its decision proof, which the answer spends.
    let mut answerer = crate::hub::person::Answerer::of(conn.is_person(), params);
    // Who answered, when a person other than the owner did (`author.rs`): a label only.
    let author = crate::author::author(params)?;
    answerer.author = author.as_ref();
    // The paired machine that answers, for D13 (`Hub::local_claude_refusal`) and the rules the
    // owner's phone as the app skips (`Hub::held_to_web`, T45).
    let device = super::super::remote_guard::sending_device(conn, params);
    answerer.device = device.as_deref();
    // A notification's one-tap choice (`hub/ask_choices.rs`): the option and answers it
    // stands for, then the same answer and checks.
    // One that is not a string is refused, never read as no choice (a cancel).
    if let Some(choice) = params.get("choiceId").filter(|v| !v.is_null()) {
        // It carries its device only from the owner's phone as the app (T45): any other device's
        // one-tap answer, a phone another daemon vouches for included, stays held to the whole
        // Web check it had (`Hub::web_answer_check`), never to its Full-access path.
        answerer.device = device.as_deref().filter(|d| hub.owner_phone_as_app(Some(d)));
        let choice =
            choice.as_str().ok_or_else(|| RpcError::invalid_params("choiceId must be a string"))?;
        let answered = answers.as_ref().is_some_and(|a| !a.is_null());
        if option.is_some() || answered || annotations.is_some() {
            return Err(RpcError::invalid_params(
                "choiceId goes alone: no optionId, answers or annotations beside it",
            ));
        }
        hub.respond_choice(&s, pid, choice, answered_by, answerer, control).await?;
        return Ok(json!({}));
    }
    // "Fork first" (`fork_risky.rs`): the app forked this machine; only the person's
    // allow may name the copy as the step's checkpoint.
    let checkpoint = match params.get("forkCheckpoint").filter(|v| !v.is_null()) {
        Some(carried) => {
            if !conn.is_person() {
                return Err(RpcError::invalid_params(crate::hub::person::REASON));
            }
            Some(hub.fork_checkpoint(&s, pid, option.as_deref(), carried)?)
        }
        None => None,
    };
    hub.respond_permission_annotated(
        &s,
        pid,
        option,
        answers,
        annotations,
        answered_by,
        answerer,
        control,
    )
    .await?;
    Ok(checkpoint.map_or_else(|| json!({}), |c| json!({"forkCheckpoint": c})))
}
