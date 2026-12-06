#!/usr/bin/env bash
# A scratch database for one CI job: a random password, masked, and the container's port published on 127.0.0.1
# only, on a free host port (two jobs on one runner host never collide).
#
# Leo, 2026-12-06: "Ok well just don't open these things to the internet + don't have dummy passwords?"
# A workflow `services:` container cannot take a password a step makes, so jobs start their database here instead.
# Detectors: tests/test_ci_no_literal_passwords.py (no literal password) and tests/test_ci_no_public_ports.py (no
# port published on every interface).
#
#   scratch-db.sh start postgres PREFIX IMAGE [DB] [USER]
#   scratch-db.sh start mysql    PREFIX IMAGE [DB]
#   scratch-db.sh stop                      (every container this job started; run it with if: always())
#
# start writes to $GITHUB_ENV: PREFIX_HOST (127.0.0.1), PREFIX_PORT, PREFIX_USER, PREFIX_PASSWORD, PREFIX_DB,
# PREFIX_URL (scheme://user:password@127.0.0.1:port/db) and PREFIX_CONTAINER. URL_VARS="A B" also writes the URL to
# each of those names (DATABASE_URL, for one). Calling start again for the same PREFIX (a container that went away)
# replaces them all.
set -euo pipefail

list="${RUNNER_TEMP:-/tmp}/scratch-db-containers"
env_out="${GITHUB_ENV:-/dev/stdout}"

case "${1:-}" in
  stop)
    [ -f "$list" ] || exit 0
    while read -r name; do
      [ -n "$name" ] && docker rm -f "$name" >/dev/null 2>&1 && echo "removed $name"
    done < "$list"
    : > "$list"
    exit 0
    ;;
  start) ;;
  *) echo "usage: $0 start postgres|mysql PREFIX IMAGE [DB] [USER] | stop" >&2; exit 2 ;;
esac

kind="${2:?postgres or mysql}"
prefix="${3:?an env prefix, e.g. PG}"
image="${4:?an image}"
db="${5:-}"
user="${6:-}"

pw="$(openssl rand -hex 24)"
[ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$pw"

case "$kind" in
  postgres)
    cport=5432 scheme=postgres user="${user:-postgres}" db="${db:-postgres}"
    envs=(-e "POSTGRES_PASSWORD=$pw" -e "POSTGRES_USER=$user" -e "POSTGRES_DB=$db")
    # Over TCP: the image's init server listens on its socket only, so a socket check reads ready too early.
    ready=(pg_isready -h 127.0.0.1 -U "$user" -d "$db")
    ;;
  mysql)
    cport=3306 scheme=mysql user=root db="${db:-mysql}"
    envs=(-e "MYSQL_ROOT_PASSWORD=$pw" -e "MYSQL_DATABASE=$db")
    # Over TCP with the password: the init server runs with --skip-networking, and the database exists only after.
    ready=(sh -c 'mysql -h 127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT 1" "$MYSQL_DATABASE"')
    ;;
  *) echo "scratch-db.sh: unknown kind $kind (postgres or mysql)" >&2; exit 2 ;;
esac

name="ci-scratch-$kind-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-job}-$(openssl rand -hex 3)"
name="$(printf '%s' "$name" | tr -c 'A-Za-z0-9_.-' '-')"
docker run -d --rm --name "$name" --label cmux-ci-scratch-db=1 -p "127.0.0.1::$cport" "${envs[@]}" "$image" >/dev/null
echo "$name" >> "$list"

port=""
for _ in $(seq 1 120); do
  port="$(docker port "$name" "$cport/tcp" 2>/dev/null | sed -n 's/^127\.0\.0\.1://p' | head -n 1)"
  if [ -n "$port" ] && docker exec "$name" "${ready[@]}" >/dev/null 2>&1 \
    && timeout 3 bash -c "</dev/tcp/127.0.0.1/$port" 2>/dev/null; then
    url="$scheme://$user:$pw@127.0.0.1:$port/$db"
    {
      echo "${prefix}_HOST=127.0.0.1"
      echo "${prefix}_PORT=$port"
      echo "${prefix}_USER=$user"
      echo "${prefix}_PASSWORD=$pw"
      echo "${prefix}_DB=$db"
      echo "${prefix}_URL=$url"
      echo "${prefix}_CONTAINER=$name"
      for v in ${URL_VARS:-}; do echo "$v=$url"; done
    } >> "$env_out"
    echo "scratch $kind $name is up on 127.0.0.1:$port"
    exit 0
  fi
  sleep 1
done
echo "::error::scratch $kind $name did not become ready in 120 s"
docker logs "$name" 2>&1 | tail -40 || true
exit 1
