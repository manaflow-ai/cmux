//! `--make-room`: free the machine a cap refusal offers, then start once more. Moved out of
//! `cloud_start_chat.rs` unchanged.

use super::*;

/// `--make-room` after a cap refusal: free the machine the refusal offers, then start once more. A
/// delete frees room at once. An archive keeps the machine until its disk is archived, so the run
/// ends there and says to ask again once it is gone; from the CLI the archive may also need a person
/// (cloud_retention.rs), which that step's own answer says.
pub(super) fn make_room(
    runner: &mut dyn Runner,
    request: &Request,
    began: Instant,
    outcome: Outcome,
) -> Outcome {
    let Outcome::Failed { error, .. } = &outcome else { return outcome };
    if at(error, "code").as_str() != Some("cloud.machine_cap") {
        return outcome;
    }
    let Some(room) = at(at(error, "details"), "make_room").as_object().and_then(|room| {
        Some(cap::Room {
            machine: room.get("machine_id")?.as_str()?.to_owned(),
            name: room.get("name")?.as_str()?.to_owned(),
            archive: room.get("how")?.as_str()? == "archive",
        })
    }) else {
        return outcome;
    };
    // An archive picks from the Cloud app's own records (keep and last use on every one), never
    // from the list's rows alone, which have neither.
    let room = if room.archive {
        let read = ["apps", "run", "cmux/cloud", "cloud.machine.list", "--args", "{\"limit\":100}"];
        let records = step_result(&runner.cmux(&read.map(str::to_owned)));
        match records.ok().and_then(|records| cap::oldest_paused(&cap::machine_rows(&records))) {
            Some(room) => room,
            None => {
                return failed(
                    "cloud.make_room_failed",
                    "no paused machine nobody kept could be read to archive; archive one from the \
                     app's Cloud page, then run this command again",
                    json!({"make_room": room.json()}),
                    1,
                );
            }
        }
    } else {
        room
    };
    // A delete of a machine that is already gone made the room all the same (deleted in the meantime, or the
    // fault drill's id no machine has, start_fault.rs): the start runs again.
    if let Err(refused) = step_result(&runner.cmux(&room.command()))
        && !(!room.archive && machine_gone(&refused))
    {
        let message = at(&refused, "message").as_str().unwrap_or("it was refused").to_owned();
        return failed(
            "cloud.make_room_failed",
            format!("could not free {} to make room: {message}", room.name),
            json!({"make_room": room.json(), "app": refused}),
            1,
        );
    }
    if room.archive {
        return failed(
            "cloud.make_room_archiving",
            format!(
                "archiving {}: it is deleted once its archive is ready; then run `{}` again",
                room.name,
                again_command(request, &request.machine)
            ),
            json!({"make_room": room.json()}),
            1,
        );
    }
    // The rerun makes a new machine too: one that never comes up is replaced the same way, by the recovery table
    // that called this (recover.rs). The rerun keeps the run's one deadline: `--timeout` counts from the command's
    // start, not from here.
    let until = request.until.or(Deadline::of(request, began).0);
    let again = Request { make_room: false, until, ..request.clone() };
    run_once(runner, &again)
}
