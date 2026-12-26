//! `cmux remote exec`'s stdin on its way to the command.

use super::*;

/// Sends local stdin to the process in order, with up to
/// STDIN_WRITES_IN_FLIGHT writes unacknowledged, and EOF at local EOF. It runs
/// beside the output loop so a command blocked on a full stdout can never
/// stall its own input. A write the daemon refuses (the command closed stdin
/// or exited) stops forwarding.
///
/// On a PTY, EOF is the daemon's one Control-D, which ends input only at the
/// start of a line: after an unterminated line it just hands that line to
/// the reader. So when the last byte sent was not a newline, an extra
/// Control-D goes first to release the line (`printf foo | ... --tty -- cat`).
pub(super) async fn forward_stdin(client: &WorkspaceClient, process: ProcessId, tty: bool) {
    let Ok(input) = spawn_stdin_reader() else { return };
    forward_stdin_chunks(input, tty, STDIN_WRITES_IN_FLIGHT, |write_id, data, eof| {
        if tty {
            client.person_types(&data);
        }
        let request = WorkspaceRequest::WriteProcess {
            process,
            write_id,
            data: ByteString::from_bytes(&data),
            eof,
        };
        Box::pin(async move {
            let pending = client.begin_request(request).await.ok()?;
            Some(Box::pin(async move { pending.receive().await.is_ok() }) as StdinAck<'_>)
        })
    })
    .await;
}
