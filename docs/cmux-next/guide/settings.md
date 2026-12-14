# Settings reference

Every setting, its key, and its default.

Open Settings with Cmd+, or edit ~/.config/cmux/cmux-next.json. The key below is the path in that file: dots go one level down.

```json
{
  "history": { "commandRetentionDays": 30 }
}
```

This page is generated from the settings schema, so it matches the app.

Run `cmux settings list` to read effective values and defaults from the running session, or `cmux settings list --keys` to enumerate the installed build's setting keys without an app connection. `cmux settings schema` prints the JSON Schema without an app connection.
