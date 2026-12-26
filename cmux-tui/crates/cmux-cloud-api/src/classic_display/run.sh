set -eu
path="$HOME/.cmux/cmux-display"
# A helper that answers stays as it is, whichever app installed it: its running desktops are its own.
if ! "$path" list > /dev/null 2>&1; then
  mkdir -p "$HOME/.cmux"
  candidate="$(mktemp "$HOME/.cmux/cmux-display.XXXXXX")"
  printf %s "@SOURCE@" | base64 -d > "$candidate"
  chmod 700 "$candidate"
  mv -f "$candidate" "$path"
  # The service takes a lock, so a second one ends at once. Only it needs the login
  # environment: new desktops inherit it (agent routing, BROWSER, CA certificates).
  nohup /bin/bash -lc "exec \"$path\" serve" > "$HOME/.cmux/display-service.log" 2>&1 &
  for attempt in $(seq 1 100); do
    "$path" list > /dev/null 2>&1 && break
    sleep 0.1
  done
fi
"$path" @ACTION@
