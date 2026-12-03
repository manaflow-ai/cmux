#!/usr/bin/env bash
# Every workflow job that can take a Linux label and builds Rust gives its runner slot a CARGO_HOME of its own
# before its first cargo use: the runner-cargo-home action, setup-cmux-tui-rust (which ends by running it), or a
# CARGO_HOME of the job's own set in the workflow, job or step env.
#
# Why: the owned elastic Linux hosts run 20-30 runner slots each, every one as user runner with HOME /home/runner,
# so a job that runs cargo against the default CARGO_HOME builds from the one ~/.cargo/registry/src every slot
# shares. A sibling slot's Swatinem/rust-cache post step (cleanRegistry), its "Strip the workspace's own output before
# the R2 save" step (rm -rf "$REGISTRY/src") or its R2 registry restore then removes crate sources under a running
# build, and cargo fails with "could not parse/generate dep info at: .../target/debug/deps/<crate>-*.d ... No such file
# or directory" or "could not execute process `rustc ...`" with a cwd under ~/.cargo/registry/src. cmux#73072 made
# runner-cargo-home.sh see the elastic slots; a job that never runs it still shares ~/.cargo, and so does a job that
# strips or restores the registry before it.
#
# Derived, not listed:
# - A job can take a Linux label when its runs-on (with its matrix, when runs-on reads one) names a Linux label,
#   pool or variable, or names no macOS or Windows one (a label from an input or another job's output counts).
# - A step uses cargo when it is Swatinem/rust-cache, a local composite action that uses cargo before it gives the
#   runner its own CARGO_HOME (cargo-build-r2 keys, restores and strips the registry), or a run block that runs a
#   cargo command that compiles or fills the registry (build, test, check, clippy, nextest, run, install, fetch, ...;
#   not --version, metadata or tree), names the registry under CARGO_HOME (an R2 registry key, restore or strip), or
#   runs a repository shell script that does either: one that runs cargo itself, one that runs such a script, and
#   ci/run, the step table's runner, when the table's steps run cargo. A script counts where a step runs it (as a
#   command, or the argument of bash, python3, exec, source, timeout and the like), not where a step names it (cp, grep,
#   git checkout). A Python script is not judged by its text: the ones that run cargo do so in some modes only (plan,
#   route and report modes run none), and every job that compiles through one sets up Rust first.
# - A step gives the runner its own CARGO_HOME when it is a local composite action that does so before any cargo
#   use (runner-cargo-home, setup-cmux-tui-rust), runs runner-cargo-home.sh, or writes a CARGO_HOME other than the
#   shared $HOME/.cargo to GITHUB_ENV. A container job runs under the container's own HOME and is listed apart.
#
# Prints the inventory (one line per Linux Rust job: covered, container or gap) and fails on any gap.
set -euo pipefail

export LC_ALL=C
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

TAB=$'\t'
WS="[ ${TAB}]"
NWS="[^ ${TAB}]"
# Every line is matched with a space on each side, so no pattern needs an anchor inside an alternation (mawk, the
# Ubuntu awk, and gawk read these alike). Before cargo: a character that cannot be part of a longer word or path
# (.cargo, $cargo_home); after the subcommand: one that cannot continue it.
PRE='[^A-Za-z0-9_.$-]'
SUB='(build|test|check|clippy|nextest|run|rustc|doc|bench|install|zigbuild|xwin|llvm-cov|ndk|fetch|vendor|package|publish|hack|chef|auditable|xtask|insta|udeps|semver-checks|bloat|expand)'
FLAGS="(${WS}+[+]${NWS}+)?(${WS}+-${NWS}+)*"
END='[^A-Za-z0-9_-]'
export CARGO_USE_RE="${PRE}cargo${FLAGS}${WS}+${SUB}${END}|[\$][{]?(CARGO|cargo)[}]?[\"']?${FLAGS}${WS}+${SUB}${END}|[[(][\"']cargo[\"']${WS}*,${WS}*[\"']${SUB}[\"']|${PRE}(wasm-pack${WS}+(build|test)|maturin${WS}+(build|develop))${END}"
export CARGO_REGISTRY_RE='CARGO_HOME(:-[^}]*)?[}]?/registry'
export CARGO_VERSION_RE="cargo(${WS}+[+]${NWS}+)?(${WS}+[a-z-]+)?${WS}+(--version|-V)"

# Shared by the programs below.
read -r -d '' LIB_AWK <<'AWK' || true
# Whether line l runs path p: an occurrence that is the whole path (not run_x.py for run, nor x.sh.bak), with only
# a command start, a launcher (bash, python3, exec, source, timeout, ...), its flags or NAME=value words before it.
# sib: p is a file name and the occurrence follows a slash (a script's sibling, "$(dirname "$0")/x.sh").
function runs_path(l, p, sib,   at, i, before, after) {
  at = 0
  while ((i = index(substr(l, at + 1), p)) > 0) {
    at += i
    before = (at > 1) ? substr(l, at - 1, 1) : ""
    after = substr(l, at + length(p), 1)
    if (after ~ /[A-Za-z0-9_.\/-]/) continue
    if (sib) { if (before != "/") continue }
    else if (before ~ /[A-Za-z0-9_.-]/) continue
    if (launches(substr(l, 1, at - 1))) return 1
  }
  return 0
}
function launches(pre,   changed) {
  pre = " " pre
  # The path's own prefix: quotes, a slash, ./ or ../, $VAR, ${...}, ${{ ... }} or $(...); never a plain folder
  # (scripts/ci/run is not ci/run).
  while (sub(/(["'\/]|[.][.]?\/|[$][A-Za-z_][A-Za-z0-9_]*|[$][{][^{}][^}]*[}]|[$][{][{][^}]*[}][}]|[$][(][^()]*[)])$/, "", pre)) ;
  do {
    changed = 0
    if (sub(/[ \t]+$/, "", pre)) changed = 1
    if (sub(/[ \t]-[-A-Za-z0-9_=.,]*$/, "", pre)) changed = 1
    if (sub(/[ \t][A-Za-z_][A-Za-z0-9_]*=("[^"]*"|'[^']*'|[^ \t"']+)$/, "", pre)) changed = 1
    if (sub(/[ \t][0-9]+[smh]?$/, "", pre)) changed = 1
  } while (changed)
  if (pre ~ /^[ \t]*$/) return 1
  return pre ~ /([;&|({!]|[$][(]|[ \t\/](then|do|else|if|while|until|exec|source|[.]|python3?|bash|sh|env|time|timeout|nice|sudo|run|bun|node|xargs|[A-Za-z0-9_-]*retry[A-Za-z0-9_.-]*|timeout[.]sh))$/
}
# A line as the matchers read it: padded, its echo or printf text and a cargo version query gone.
function plain(l) {
  l = " " l " "
  sub(/[ \t;&|(](echo|printf)[ \t].*$/, " ", l)
  gsub(version_re, " ", l)
  return l
}
AWK

# Shell scripts and step tables that run cargo themselves (or name its registry), one repo-relative path a line.
read -r -d '' DIRECT_AWK <<'AWK' || true
BEGIN { use_re = ENVIRON["CARGO_USE_RE"]; reg_re = ENVIRON["CARGO_REGISTRY_RE"]; version_re = ENVIRON["CARGO_VERSION_RE"] }
FNR == 1 { hit = ($0 ~ /^#!.*(python|node|bun)/) }
hit { next }
/^[ \t]*(#|\/\/)/ { next }
$0 ~ reg_re || plain($0) ~ use_re { print FILENAME; hit = 1 }
AWK

# Shell scripts that run one of DIRECT_LIST's files: by its repo path, or a sibling by its name.
read -r -d '' CALLS_AWK <<'AWK' || true
BEGIN {
  n = 0
  while ((getline l < ENVIRON["DIRECT_LIST"]) > 0) {
    if (l == "") continue
    n++; d[n] = l; listed[l] = 1
    dir[n] = l; sub(/\/[^\/]*$/, "", dir[n])
    base[n] = l; sub(/^.*\//, "", base[n])
  }
}
FNR == 1 { hit = (FILENAME in listed) || ($0 ~ /^#!.*(python|node|bun)/); mydir = FILENAME; sub(/\/[^\/]*$/, "", mydir) }
hit { next }
!index($0, "/") || /^[ \t]*#/ { next }
{
  for (i = 1; i <= n; i++) {
    if (!index($0, base[i])) continue
    if (runs_path($0, d[i], 0) || (dir[i] == mydir && runs_path($0, base[i], 1))) { print FILENAME; hit = 1; break }
  }
}
AWK

# The scan. SCAN_MODE=action reads .github/actions/*/action.yml and prints "name<TAB>class": P when its steps give
# the runner its own CARGO_HOME before any cargo use, U when a cargo use comes first, N for neither.
# SCAN_MODE=workflow reads workflows and prints, for each job that can take a Linux label and uses cargo or sets up
# Rust: status, file, job line, job, use line, use, own-home line, own-home source ("-" for none).
read -r -d '' SCAN_AWK <<'AWK' || true
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function unquote(s) { s = trim(s); if (s ~ /^".*"$/ || s ~ /^'.*'$/) s = substr(s, 2, length(s) - 2); return s }
function lead(s) { match(s, /^ */); return RLENGTH }
function keyof(s,   t) {
  t = s; sub(/^ *(- +)?/, "", t); t = t " "
  if (!match(t, /^[A-Za-z0-9_.-]+[ \t]*:[ \t]/)) return ""
  t = substr(t, 1, RLENGTH); sub(/[ \t]*:[ \t]*$/, "", t); return t
}
function valof(s,   t) { t = s; sub(/^ *(- +)?[A-Za-z0-9_.-]+[ \t]*:[ \t]*/, "", t); return t }
function nocomment(v) { sub(/[ \t]+#.*$/, "", v); return v }
# A CARGO_HOME value of the job's own: anything but the shared $HOME/.cargo (dtolnay/rust-toolchain writes that one).
function own_home(v) {
  v = unquote(nocomment(v))
  return v != "" && v !~ /^([$][{]?HOME[}]?|~|[$][{][{] *env[.]HOME *[}][}]|\/home\/[^\/]+)\/[.]cargo\/?$/
}
function classify(uses, run, cond,   u, name, n, i, k, a, raw, l) {
  if (cond ~ /runner[.]environment[ \t]*!=[ \t]*'self-hosted'/) return ""
  if (uses != "") {
    u = tolower(uses)
    if (u ~ /^swatinem\/rust-cache@/) return "U\trust-cache"
    if (match(uses, /[.]github\/actions\/[^ \t"'@#]+/)) {
      name = substr(uses, RSTART + 16, RLENGTH - 16); sub(/\/+$/, "", name)
      if (aclass[name] == "P") return "P\taction " name
      if (aclass[name] == "U") return "U\taction " name
    }
    return ""
  }
  if (run == "") return ""
  n = split(run, a, "\n"); raw = ""
  for (i = 1; i <= n; i++) if (a[i] !~ /^[ \t]*#/) raw = raw " " a[i] " \n"
  if (raw ~ /runner-cargo-home[.]sh/) return "P\trunner-cargo-home.sh"
  if (raw ~ /CARGO_HOME=/ && raw ~ /GITHUB_ENV/ && raw !~ /([$][{]?HOME[}]?|~)\/[.]cargo\/?[ \t"'}]/) return "P\tCARGO_HOME to GITHUB_ENV"
  if (raw ~ reg_re) return "U\tcargo registry path"
  for (i = 1; i <= n; i++) {
    if (a[i] ~ /^[ \t]*#/) continue
    l = plain(a[i])
    gsub(/ci\/run[ \t]+route/, " ", l)
    if (l ~ use_re) return "U\tcargo"
    if (!index(l, "/")) continue
    for (k = 1; k <= n_scripts; k++) if (index(l, scripts[k]) && runs_path(l, scripts[k], 0)) return "U\tscript " scripts[k]
  }
  return ""
}
function linux_capable(   t, free) {
  t = runs
  if (t ~ /matrix[.]/) t = t " " strat
  if (t ~ /[Ll]inux|LINUX|cmux-gcp-|cmux-owned-build|cmux-has-netem/) return 1
  free = t; gsub(/[$][{][{][^}]*[}][}]/, " ", free)
  if (free ~ /ubuntu/) return 1
  if (t ~ /[Mm][Aa][Cc][Oo][Ss]|_MAC|cmux-mac|mac-(gateway|gui|nightly|std)|glaeda|[Ww]indows|WINDOWS|darwin/) return 0
  return 1
}
function new_step(rest) {
  end_step(); in_step = 1; sline = FNR; suses = ""; runbuf = ""; skey = ""; shome = ""; sif = ""; ranchor = ""
  if (rest != "") step_key(rest)
}
function step_key(s,   k, v) {
  k = keyof(s); v = valof(s); skey = k
  if (k == "uses") suses = unquote(nocomment(v))
  else if (k == "if") sif = v
  else if (k == "run") {
    if (match(v, /^&[A-Za-z0-9_-]+/)) { ranchor = substr(v, 2, RLENGTH - 1); v = trim(substr(v, RLENGTH + 1)) }
    if (match(v, /^[*][A-Za-z0-9_-]+/)) { runbuf = run_anchor[substr(v, 2, RLENGTH - 1)]; skey = ""; return }
    runbuf = (v ~ /^[|>]/) ? "" : unquote(v)
  }
}
function step_line(sd,   rest) {
  if (ind == sd && line ~ /^ *- /) { rest = line; sub(/^ *- +/, "", rest); new_step(rest); return }
  if (!in_step) return
  if (ind == sd + 2) { step_key(substr(line, sd + 3)); return }
  if (ind > sd + 2) {
    if (skey == "run") runbuf = runbuf "\n" line
    else if (skey == "env" && ind == sd + 4 && keyof(line) == "CARGO_HOME") shome = valof(line)
  }
}
function end_step(   c) {
  if (!in_step) return
  in_step = 0
  if (ranchor != "") run_anchor[ranchor] = runbuf
  c = classify(suses, runbuf, sif)
  if (c == "") return
  nev++; ev_kind[nev] = substr(c, 1, 1); ev_detail[nev] = substr(c, 3); ev_line[nev] = sline; ev_own[nev] = own_home(shome)
}
function start_job(id) {
  job = id; jline = FNR; runs = ""; strat = ""; job_home = ""; jkey = ""; reusable = 0; container = 0; nev = 0; in_step = 0
}
function job_key(k, v,   name) {
  jkey = k
  if (k == "runs-on") {
    v = nocomment(v)
    if (match(v, /^&[A-Za-z0-9_-]+/)) { name = substr(v, 2, RLENGTH - 1); v = trim(substr(v, RLENGTH + 1)); runs_anchor[name] = v }
    else if (match(v, /^[*][A-Za-z0-9_-]+/)) v = runs_anchor[substr(v, 2, RLENGTH - 1)]
    runs = v
  } else if (k == "uses") reusable = 1
  else if (k == "container") container = 1
  else if (k == "strategy") strat = v
}
function action_class(   i, covered, cls) {
  cls = "N"; covered = 0
  for (i = 1; i <= nev; i++) {
    if (ev_kind[i] == "P") { covered = 1; if (cls == "N") cls = "P"; continue }
    if (!covered && !ev_own[i]) { cls = "U"; break }
  }
  print job "\t" cls
}
function end_job(   i, covered, how, first, gap, prov, status, at, own) {
  end_step()
  if (job == "") return
  if (MODE == "action") { action_class(); job = ""; return }
  if (nev && !reusable && linux_capable()) {
    covered = own_home(wf_home) || own_home(job_home)
    how = covered ? "the job's env CARGO_HOME" : "-"
    first = 0; gap = 0; prov = 0
    for (i = 1; i <= nev; i++) {
      if (ev_kind[i] == "P") { if (!covered) { covered = 1; prov = i }; continue }
      if (!first) first = i
      if (!covered && !ev_own[i]) { gap = i; break }
    }
    if (how == "-" && first && ev_own[first] && !prov) how = "the step's env CARGO_HOME"
    status = container ? "CONTAINER" : (gap ? "GAP" : "COVERED")
    at = gap ? gap : first
    # No empty field: the reader splits on tabs, and bash's read folds empty tab-separated fields.
    own = prov ? ev_line[prov] "\t" ev_detail[prov] : "-\t" how
    print status "\t" file "\t" jline "\t" job "\t" (at ? ev_line[at] "\t" ev_detail[at] : "-\t-") "\t" own
  }
  job = ""
}
BEGIN {
  MODE = ENVIRON["SCAN_MODE"]; use_re = ENVIRON["CARGO_USE_RE"]; reg_re = ENVIRON["CARGO_REGISTRY_RE"]; version_re = ENVIRON["CARGO_VERSION_RE"]
  n_scripts = 0
  f = ENVIRON["CARGO_SCRIPTS"]
  if (f != "") while ((getline l < f) > 0) if (l != "") scripts[++n_scripts] = l
  f = ENVIRON["ACTION_CLASSES"]
  if (f != "") while ((getline l < f) > 0) { split(l, parts, "\t"); aclass[parts[1]] = parts[2] }
}
FNR == 1 {
  end_job(); file = FILENAME; top = ""; wf_home = ""; akey = ""; split("", run_anchor); split("", runs_anchor)
  if (MODE == "action") { name = FILENAME; sub(/^.*[.]github\/actions\//, "", name); sub(/\/action[.]ya?ml$/, "", name); start_job(name) }
}
{
  line = $0; sub(/\r$/, "", line)
  if (line ~ /^[ \t]*$/) { if (in_step && skey == "run") runbuf = runbuf "\n"; next }
  if (line ~ /^[ \t]*#/) next
  ind = lead(line)
  if (ind == 0) { if (MODE == "action") end_step(); else end_job(); top = keyof(line); next }
  if (MODE == "action") {
    if (top != "runs") next
    if (ind == 2) { end_step(); akey = keyof(line); next }
    if (akey == "steps") step_line(4)
    next
  }
  if (top == "env") { if (ind == 2 && keyof(line) == "CARGO_HOME") wf_home = valof(line); next }
  if (top != "jobs") next
  if (ind == 2) { end_job(); start_job(keyof(line)); next }
  if (job == "") next
  if (ind == 4) { end_step(); job_key(keyof(line), valof(line)); next }
  if (jkey == "runs-on") { runs = runs " " nocomment(trim(line)); next }
  if (jkey == "strategy") { strat = strat " " trim(line); next }
  if (jkey == "env") { if (ind == 6 && keyof(line) == "CARGO_HOME") job_home = valof(line); next }
  if (jkey == "steps") step_line(6)
}
END { end_job() }
AWK

# scan ROOT OUT: writes the inventory of ROOT's workflows to OUT (and OUT.scripts, OUT.actions beside it).
scan() {
  local root="$1" out="$2" d round
  local dirs=()
  # The folders workflows run scripts from (a workflow runs a script from another folder rarely, and none that
  # runs cargo on Linux today).
  for d in scripts ci .github/scripts cmux-tui/scripts cmux-tui/bindings cmux-tui/build-support cmux-next-ios/scripts; do
    if [ -d "$root/$d" ]; then dirs+=("$d"); fi
  done
  : > "$out.candidates"
  if [ "${#dirs[@]}" -gt 0 ]; then
    { (cd "$root" && find "${dirs[@]}" \( -name node_modules -o -name target -o -name .build \) -prune -o -type f -print) \
        | grep -E '[.](sh|bash|toml)$|(^|/)[^./]+$' \
        | grep -v -E '(^|/)(test_[^/]*|[^/]*_test[.][a-z]+|[^/]*[.]test[.][a-z]+)$|(^|/)tests?/' \
        | sort > "$out.candidates"; } || true
  fi
  : > "$out.direct"
  if [ -s "$out.candidates" ]; then
    (cd "$root" && tr '\n' '\0' < "$out.candidates" | xargs -0 -r awk "$LIB_AWK
$DIRECT_AWK") | sort -u > "$out.direct"
  fi
  # A step table (toml) is not run by its path; its runner is: the table's cargo is ci/run's.
  {
    grep -v -E '[.]toml$' "$out.direct" || true
    if grep -q -E '^ci/steps' "$out.direct"; then echo "ci/run"; fi
  } | sort -u > "$out.scripts"
  # Then every shell script that runs one of those, until no more are found.
  { grep -v -E '[.]toml$' "$out.candidates" || true; } > "$out.shell"
  for round in 1 2 3 4 5 6; do
    if [ ! -s "$out.scripts" ] || [ ! -s "$out.shell" ]; then break; fi
    (cd "$root" && tr '\n' '\0' < "$out.shell" | DIRECT_LIST="$out.scripts" xargs -0 -r awk "$LIB_AWK
$CALLS_AWK") | sort -u | comm -13 "$out.scripts" - > "$out.more"
    if [ ! -s "$out.more" ]; then break; fi
    sort -u "$out.scripts" "$out.more" -o "$out.scripts"
  done
  # Twice, so an action that uses another local action reads that one's class.
  : > "$out.actions"
  if [ -d "$root/.github/actions" ]; then
    for round in 1 2; do
      (cd "$root" && find .github/actions -name 'action.y*ml' | sort | tr '\n' '\0' \
        | SCAN_MODE=action CARGO_SCRIPTS="$out.scripts" ACTION_CLASSES="$out.actions" xargs -0 -r awk "$LIB_AWK
$SCAN_AWK") > "$out.actions.next"
      mv "$out.actions.next" "$out.actions"
    done
  fi
  (cd "$root" && find .github/workflows -maxdepth 1 -name '*.y*ml' | sort | tr '\n' '\0' \
    | SCAN_MODE=workflow CARGO_SCRIPTS="$out.scripts" ACTION_CLASSES="$out.actions" xargs -0 -r awk "$LIB_AWK
$SCAN_AWK") > "$out"
}

describe() { # one inventory line, readable
  local status="$1" file="$2" jline="$3" job="$4" uline="$5" use="$6" pline="$7" prov="$8" first from
  first="first cargo use at line $uline ($use)"
  [ "$uline" != "-" ] || first="no cargo use of its own before or after"
  from="$prov"
  [ "$pline" = "-" ] || from="line $pline ($prov)"
  case "$status" in
    COVERED) printf 'covered    %s:%s %s: %s; own CARGO_HOME from %s\n' "$file" "$jline" "$job" "$first" "$from" ;;
    CONTAINER) printf 'container  %s:%s %s: %s, under the container HOME\n' "$file" "$jline" "$job" "$first" ;;
    GAP) printf 'GAP        %s:%s %s: line %s (%s) uses cargo before the job has a CARGO_HOME of its own\n' \
           "$file" "$jline" "$job" "$uline" "$use" ;;
  esac
}

errors=0
fail() { echo "FAIL: $*" >&2; errors=$((errors + 1)); }

# ---- Self-test: a small tree, so the parser's every rule is pinned before it judges the repository. ----
fx="$TMP/fx"
mkdir -p "$fx/.github/workflows" "$fx/.github/actions/runner-cargo-home" "$fx/.github/actions/provide" \
  "$fx/.github/actions/build" "$fx/.github/actions/nested" "$fx/scripts/ci" "$fx/ci"
# Fixture paths are written @S@/NAME (its scripts folder), @A@/NAME (actions), @W@/NAME (workflows), so this file
# spells no repository path (the shell guards' reads map would take one for this guard's input).
put() {
  local to
  to="$(printf '%s' "$1" | sed -e 's#@S@#scripts/ci#; s#@A@#.github/actions#; s#@W@#.github/workflows#')"
  sed -e 's#@S@#scripts/ci#g; s#@A@#.github/actions#g; s#@W@#.github/workflows#g' > "$fx/$to"
}
put @A@/runner-cargo-home/action.yml <<'YAML'
name: own home
runs:
  using: composite
  steps:
    - shell: bash
      run: bash "$GITHUB_ACTION_PATH/runner-cargo-home.sh"
YAML
put @A@/provide/action.yml <<'YAML'
name: toolchain, then own home
runs:
  using: composite
  steps:
    - name: toolchain
      shell: bash
      run: |
        rustup toolchain install stable
        cargo --version
        PATH="$dir:$PATH" cargo nextest --version
        echo "::warning::a cargo nextest command will fail"
    - name: own home
      shell: bash
      run: bash "$GITHUB_ACTION_PATH/../runner-cargo-home/runner-cargo-home.sh"
YAML
put @A@/build/action.yml <<'YAML'
name: keys the registry
runs:
  using: composite
  steps:
    - name: key
      shell: bash
      run: |
        echo "registry=${CARGO_HOME:-$HOME/.cargo}/registry" >> "$GITHUB_OUTPUT"
YAML
put @A@/nested/action.yml <<'YAML'
name: uses the registry action
runs:
  using: composite
  steps:
    - uses: ./@A@/build
YAML
put @S@/build-it.sh <<'SH'
#!/usr/bin/env bash
# cargo build in a comment is not a use
cd cmux-tui && cargo --locked test --workspace
SH
put @S@/wrap.sh <<'SH'
#!/usr/bin/env bash
bash "$(dirname "$0")/build-it.sh"
SH
put @S@/wrap2.sh <<'SH'
#!/usr/bin/env bash
exec bash @S@/wrap.sh "$@"
SH
put @S@/mentions.sh <<'SH'
#!/usr/bin/env bash
cp @S@/build-it.sh "$RUNNER_TEMP/"
grep -q cargo @S@/wrap.sh
SH
put @S@/talk.sh <<'SH'
#!/usr/bin/env bash
echo "a cargo test command needs rustup"
cargo metadata --format-version 1 --no-deps
cargo tree -e normal
SH
put @S@/modes.py <<'PY'
import subprocess, sys
if sys.argv[1] == "run":
    subprocess.run(["cargo", "build"], check=True)
PY
put ci/steps.toml <<'TOML'
[step.a]
run = '''
cargo nextest run -p acpmux
'''
TOML
put @W@/w.yml <<'YAML'
name: fixture
env:
  FOO: bar
jobs:
  covered:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}
    steps:
      - uses: actions/checkout@v6
      - uses: ./.github/actions/runner-cargo-home
      - run: cargo build --locked
  gap-plain:
    runs-on: cmux-fleet-linux-x64
    steps:
      - run: |
          # cargo is fine in a comment
          cargo clippy --all-targets
  late:
    runs-on: cmux-linux
    steps:
      - run: cargo build
      - uses: ./.github/actions/runner-cargo-home
  mac:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-mac' }} # frozen-label: linux-free
    steps:
      - run: cargo build
  via-script:
    runs-on: cmux-linux
    steps:
      - run: bash @S@/wrap.sh
  via-wrapper:
    runs-on: cmux-linux
    steps:
      - run: |
          if ! out="$(bash @S@/timeout.sh --kill-after=5 300 "${{ github.workspace }}/@S@/wrap2.sh" x)"; then exit 1; fi
  sourced:
    runs-on: cmux-linux
    steps:
      - run: source "$GITHUB_WORKSPACE/@S@/build-it.sh"
  mentioned:
    runs-on: cmux-linux
    steps:
      - run: |
          cp @S@/build-it.sh "$RUNNER_TEMP/"
          git checkout "$SHA" -- @S@/wrap.sh
          bash @S@/mentions.sh
  python-modes:
    runs-on: cmux-linux
    steps:
      - run: python3 -I "$GITHUB_WORKSPACE/@S@/modes.py" plan
  python-after-setup:
    runs-on: cmux-linux
    steps:
      - uses: ./.github/actions/provide
      - run: python3 @S@/modes.py run
  placed:
    runs-on: ${{ needs.machine.outputs.label }}
    steps:
      - run: cargo build
  table:
    runs-on: cmux-linux
    steps:
      - run: ci/run route --paths-file x
      - run: ci/run run --job linux
  near-miss:
    runs-on: cmux-linux
    steps:
      - run: python3 @S@/run_x.py && bash @S@/build-it.sh.bak
  quiet:
    runs-on: cmux-linux
    steps:
      - run: |
          bash @S@/talk.sh
          echo "cargo test is how"
          cargo --version
          cargo -V
          rustc -Vv
          cargo metadata --format-version 1
  env-home:
    runs-on: cmux-linux
    env:
      CARGO_HOME: ${{ runner.temp }}/cargo
    steps:
      - run: cargo build
  action-use:
    runs-on: cmux-linux
    steps:
      - uses: ./.github/actions/build
      - uses: ./.github/actions/runner-cargo-home
  action-nested:
    runs-on: cmux-linux
    steps:
      - uses: ./.github/actions/nested
  action-provide:
    runs-on: ${{ inputs.runs-on }}
    steps:
      - uses: ./.github/actions/provide
      - uses: Swatinem/rust-cache@v2
  rust-cache:
    runs-on: cmux-linux
    steps:
      - uses: Swatinem/rust-cache@v2
      - uses: ./.github/actions/provide
  shared-env:
    runs-on: cmux-linux
    steps:
      - run: echo CARGO_HOME=${CARGO_HOME:-"$HOME/.cargo"} >> $GITHUB_ENV
      - run: cargo test
  own-env:
    runs-on: cmux-linux
    steps:
      - run: echo "CARGO_HOME=$RUNNER_TEMP/c" >> "$GITHUB_ENV"
      - run: cargo test
  step-env:
    runs-on: cmux-linux
    steps:
      - run: cargo test
        env:
          CARGO_HOME: /x
  matrix:
    runs-on: ${{ matrix.runner }}
    strategy:
      matrix:
        include:
          - runner: cmux-linux
    steps:
      - run: cargo build
  matrix-mac:
    runs-on: ${{ matrix.os }}
    strategy:
      matrix:
        os: [macos-26]
    steps:
      - run: cargo build
  windows:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'windows-2025' || vars.WINDOWS_RUNNER }}
    steps:
      - run: cargo build
  anchor-a:
    runs-on: cmux-linux
    steps:
      - uses: ./.github/actions/runner-cargo-home
      - run: &build |
          cargo build -p x
  anchor-b:
    runs-on: cmux-linux
    steps:
      - run: *build
  boxed:
    runs-on: cmux-linux
    container: rust:1.94
    steps:
      - run: cargo build
  reusable:
    uses: ./@W@/other.yml
  self-hosted-only-skip:
    runs-on: cmux-linux
    steps:
      - if: runner.environment != 'self-hosted'
        run: cargo build
YAML

scan "$fx" "$TMP/fx.out"
expect() { # STATUS JOB
  grep -q -E "^$1${TAB}[^${TAB}]*${TAB}[0-9]+${TAB}$2${TAB}" "$TMP/fx.out" \
    || fail "self-test: job $2 should be $1; the scan printed: $(cut -f1,4 "$TMP/fx.out" | tr '\t\n' ' ;')"
}
absent() { # JOB
  ! grep -q -E "^[A-Z]+${TAB}[^${TAB}]*${TAB}[0-9]+${TAB}$1${TAB}" "$TMP/fx.out" \
    || fail "self-test: job $1 should not be listed: $(grep -E "${TAB}$1${TAB}" "$TMP/fx.out" | tr '\t' ' ')"
}
for want in runner-cargo-home:P provide:P build:U nested:U; do
  grep -q -x -F "${want%%:*}${TAB}${want##*:}" "$TMP/fx.out.actions" \
    || fail "self-test: action ${want%%:*} should be ${want##*:}: $(tr '\t\n' ' ;' < "$TMP/fx.out.actions")"
done
fx_dir="scripts/ci"
for s in "$fx_dir/build-it.sh" "$fx_dir/wrap.sh" "$fx_dir/wrap2.sh" "ci/run"; do
  grep -q -x -F "$s" "$TMP/fx.out.scripts" || fail "self-test: $s should be a cargo script: $(tr '\n' ' ' < "$TMP/fx.out.scripts")"
done
for s in "$fx_dir/talk.sh" "$fx_dir/mentions.sh" "$fx_dir/modes.py"; do
  ! grep -q -x -F "$s" "$TMP/fx.out.scripts" || fail "self-test: $s should not be a cargo script"
done
expect COVERED covered
expect GAP gap-plain
expect GAP late
absent mac
expect GAP via-script
expect GAP via-wrapper
expect GAP sourced
absent mentioned
absent python-modes
expect COVERED python-after-setup
expect GAP placed
expect GAP table
absent near-miss
absent quiet
expect COVERED env-home
expect GAP action-use
expect GAP action-nested
expect COVERED action-provide
expect GAP rust-cache
expect GAP shared-env
expect COVERED own-env
expect COVERED step-env
expect GAP matrix
absent matrix-mac
absent windows
expect COVERED anchor-a
expect GAP anchor-b
expect CONTAINER boxed
absent reusable
absent self-hosted-only-skip
grep -q -E "^GAP${TAB}[^${TAB}]*${TAB}[0-9]+${TAB}late${TAB}[0-9]+${TAB}cargo${TAB}" "$TMP/fx.out" \
  || fail "self-test: the late job's gap should name its cargo step"
if [ "$errors" -gt 0 ]; then
  echo "the self-test failed; the repository scan below would not be trustworthy" >&2
  exit 1
fi
echo "ok: self-test ($(wc -l < "$TMP/fx.out" | tr -d ' ') fixture jobs listed)"

# ---- The repository. ----
scan "$ROOT" "$TMP/repo"
covered=0; gaps=0; boxed=0
echo "inventory: jobs that can take a Linux label and use cargo or set up Rust" \
  "($(wc -l < "$TMP/repo.scripts" | tr -d ' ') shell scripts run cargo; actions that use it first:" \
  "$({ grep -E "${TAB}U$" "$TMP/repo.actions" || true; } | cut -f1 | tr '\n' ' '))"
while IFS="$TAB" read -r status file jline job uline use pline prov; do
  describe "$status" "$file" "$jline" "$job" "$uline" "$use" "$pline" "$prov"
  case "$status" in
    COVERED) covered=$((covered + 1)) ;;
    CONTAINER) boxed=$((boxed + 1)) ;;
    GAP) gaps=$((gaps + 1)) ;;
  esac
done < <(sort -t "$TAB" -k1,1 -k2,2 -k3,3n "$TMP/repo")
while IFS="$TAB" read -r status file jline job uline use pline prov; do
  fail "$file:$jline $job: line $uline ($use) runs before the job has a CARGO_HOME of its own; add" \
    "\`uses: ./.github/actions/runner-cargo-home\` before it (after the toolchain install), or set up Rust with" \
    "setup-cmux-tui-rust first"
done < <(grep -E "^GAP${TAB}" "$TMP/repo" | sort -t "$TAB" -k2,2 -k3,3n || true)
if [ "$gaps" -gt 0 ]; then
  echo "the cargo scripts: $(tr '\n' ' ' < "$TMP/repo.scripts")"
fi
grep -q -x -F "setup-cmux-tui-rust${TAB}P" "$TMP/repo.actions" \
  || fail "setup-cmux-tui-rust no longer gives the runner its own CARGO_HOME before any cargo use: $(grep -E '^setup-cmux-tui-rust' "$TMP/repo.actions" || echo 'not found')"
grep -q -x -F "runner-cargo-home${TAB}P" "$TMP/repo.actions" || fail "runner-cargo-home does not run runner-cargo-home.sh"
[ "$covered" -ge 20 ] || fail "only $covered covered Rust jobs found; this scan is reading the wrong files"
echo "summary: $covered covered, $boxed in containers, $gaps gaps"
if [ "$errors" -gt 0 ]; then
  exit 1
fi
echo "ok: every job that can take a Linux label gives its runner slot its own CARGO_HOME before its first cargo use"
