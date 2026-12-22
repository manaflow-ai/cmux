//! What a spoken command asks the app to do (cmux_voice_command), for the phone's silent voice mode.
//! Swift sends the actions it offers now and runs the one this names; it never matches words itself.

/// `cmux_voice_command::resolve_json`: the catalog of actions in, the outcome out.
#[uniffi::export]
pub fn voice_command_resolve(transcript: String, catalog_json: String) -> String {
    cmux_voice_command::resolve_json(&transcript, &catalog_json)
}
