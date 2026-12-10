#!/usr/bin/env bash
# Deploys the API Worker to one environment: development | staging | production | preview-<n>.
# Production also needs CMUX_NEXT_DEPLOY_PRODUCTION=1 (CI sets it in the gated production job)
# and refuses to deploy while any migration in db/migrations is not applied to production.
# Local runs use the cf CLI's OAuth token; CI passes CLOUDFLARE_API_TOKEN.
set -euo pipefail
target="${1:?usage: deploy-worker.sh development|staging|preview-<pr>}"
cd "$(dirname "$0")/../apps/api"
export CLOUDFLARE_ACCOUNT_ID=0c1675e0def6de1ab3a50a4e17dc5656
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
  cf auth whoami >/dev/null
  CLOUDFLARE_API_TOKEN="$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/Library/Preferences/cloudflare/config/default.json')))['oauth_token'])")"
  export CLOUDFLARE_API_TOKEN
fi
case "$target" in
  production)
    [ "${CMUX_NEXT_DEPLOY_PRODUCTION:-}" = 1 ] || { echo "set CMUX_NEXT_DEPLOY_PRODUCTION=1 to deploy production" >&2; exit 2; }
    env_name=production; extra=() ;;
  development|staging) env_name="$target"; extra=() ;;
  # Previews bind the development Hyperdrive and Stack dev project (spec: previews reuse
  # development); DO state is isolated by the Worker name.
  preview-*) env_name="development"; extra=(--name "cmux-api-${target}") ;;
  *) echo "unknown target $target" >&2; exit 2 ;;
esac
umask 077
secrets="$(mktemp "${TMPDIR:-/tmp}/cmux-api-secrets.XXXXXX")"
trap 'rm -f "$secrets"' EXIT
secret_file="$HOME/.secrets/cmux-next-api-${env_name}.env"
case "$target" in preview-*) secret_file="$HOME/.secrets/cmux-next-api-preview.env" ;; esac
# CMUX_DEPLOY_NO_SECRETS=1 (the development CI job): ship code only. No --secrets-file, so the
# Worker keeps the secrets it has; the job checks first that the vars would not change either.
no_secrets=""
# CMUX_RELEASE_PROMOTE=1 (the backend.yml promote-production job): production keeps the secrets it has too,
# so CI never overwrites JWT_PRIVATE_JWK (cx-w1ald); the job holds no copy of it.
if [ "${CMUX_DEPLOY_NO_SECRETS:-}" = 1 ]; then
  { [ "$target" = development ] || { [ "$target" = production ] && [ "${CMUX_RELEASE_PROMOTE:-}" = 1 ]; }; } \
    || { echo "CMUX_DEPLOY_NO_SECRETS is for development (and the production promote job) only" >&2; exit 2; }
  no_secrets=1
elif [ -n "${JWT_PRIVATE_JWK:-}" ]; then
  printf '{"JWT_PRIVATE_JWK":%s}\n' "$(python3 -c 'import json,os;print(json.dumps(os.environ["JWT_PRIVATE_JWK"]))')" > "$secrets"
elif [ -f "$secret_file" ]; then
  python3 - "$secret_file" > "$secrets" <<'PY'
import json, sys
vals = dict(l.split("=", 1) for l in open(sys.argv[1]).read().splitlines() if "=" in l)
print(json.dumps({"JWT_PRIVATE_JWK": vals["JWT_PRIVATE_JWK"]}))
PY
else
  echo "no JWT_PRIVATE_JWK for $env_name" >&2; exit 1
fi
# Merging deploys: code ships only onto a schema that already has every migration.
# The Chief off switch redeploys the code production serves now, so the schema already fits it; a later
# migration applied ahead of its code (the rule) must not block the switch (review of #21864, P1).
if [ "${CMUX_DEPLOY_CHIEF_OFF:-}" = 1 ]; then
  echo "chief-off: the serving code again; schema verify skipped"
elif [ "$env_name" = staging ] || [ "$env_name" = production ]; then
  (cd ../../db && bun migrate.ts --env "$env_name" --verify)
fi
# Workflow names are account-wide: a preview gets its own (`cmux-automation-run-preview-<n>`)
# instead of taking over development's. The generated config sits next to the real one so
# relative paths still resolve; it is removed on exit.
config=(--config wrangler.jsonc)
case "$target" in
  preview-*)
    preview_config="wrangler.${target}.generated.jsonc"
    trap 'rm -f "$secrets" "$preview_config"' EXIT
    sed "s/\"cmux-automation-run-development\"/\"cmux-automation-run-${target}\"/" wrangler.jsonc > "$preview_config"
    grep -q "cmux-automation-run-${target}" "$preview_config" || { echo "preview workflow rename failed" >&2; exit 1; }
    # CMUX_PREVIEW_PLATFORM_WORKER=cmux-platform-preview-<n>: this preview's PLATFORM service and CLOUD_DO go to a
    # cmux-platform preview instead of cmux-platform-development, so a platform PR is checked the way the app reaches it.
    if [ -n "${CMUX_PREVIEW_PLATFORM_WORKER:-}" ]; then
      case "$CMUX_PREVIEW_PLATFORM_WORKER" in cmux-platform-preview-*[!a-z0-9-]*|cmux-platform-preview-) echo "CMUX_PREVIEW_PLATFORM_WORKER must be cmux-platform-preview-<a-z0-9->" >&2; exit 2 ;; cmux-platform-preview-[a-z0-9]*) ;; *) echo "CMUX_PREVIEW_PLATFORM_WORKER must be cmux-platform-preview-<name>" >&2; exit 2 ;; esac
      sed -i.bak "s/\"cmux-platform-development\"/\"${CMUX_PREVIEW_PLATFORM_WORKER}\"/g" "$preview_config" && rm -f "$preview_config.bak"
      grep -q "\"${CMUX_PREVIEW_PLATFORM_WORKER}\"" "$preview_config" || { echo "preview platform rebind failed" >&2; exit 1; }
    fi
    config=(--config "$preview_config") ;;
esac
# Release rails (plans/cmux-next/release-rails.md): staging and production record the serving
# version, deploy, smoke ../release-smoke.json (health + routes whose sources changed since
# CMUX_RELEASE_CHANGED_SINCE) and run `wrangler rollback` to the recorded version on red.
rails="../../../scripts/cmux-next/release/worker-release.ts"
case "$env_name" in
  staging) worker=cmux-api-staging; origin=https://cloud-api-staging.cmux.dev ;;
  # Development gets the rails in CI only (backend.yml deploy-development); local deploys stay as they were.
  development) if [ "${CMUX_RELEASE_VERIFY_STEP:-}" = 1 ]; then worker=cmux-api-development; else worker=""; fi; origin=https://cmux-api-development.debussy.workers.dev ;;
  production) worker=cmux-api; origin=https://cloud-api.cmux.dev ;;
  *) worker="" ;;
esac
case "$target" in preview-*) worker="" ;; esac
# CMUX_RELEASE_VERIFY_STEP=1 (CI): the workflow runs verify as its own always() step (it must run on a
# cancel or timeout too), from the previous version written to $RUNNER_TEMP/cmux-api-previous-version.
if [ -n "$worker" ]; then
  if [ "${CMUX_RELEASE_VERIFY_STEP:-}" = 1 ]; then
    previous="${RUNNER_TEMP:?}/cmux-api-previous-version"
  else
    previous="$(mktemp "${TMPDIR:-/tmp}/cmux-api-previous.XXXXXX")"
    trap 'rm -f "$secrets" "$previous"' EXIT
  fi
  bun "$rails" previous --worker "$worker" --wrangler ./node_modules/.bin/wrangler --out "$previous"
fi
# Production config gate (cx-f5tk4, cx-w1ald): every secret the production config needs is set
# (names only), e.g. HOME_INVITES_SEND "on" needs HOME_INVITE_FROM. Refuses before the deploy.
if [ "$env_name" = production ]; then
  # The version tag must name exactly the code that runs: no change and no untracked file (cx-w1ald review P2).
  if [ -n "$(git -C ../../.. status --porcelain --untracked-files=all)" ]; then
    echo "refused: production deploys only from a clean checkout (git status --porcelain is not empty)" >&2; exit 2
  fi
  bun ../../../scripts/cmux-next/release/prod-promote.ts config --config wrangler.jsonc
fi
# Every version names its source (cx-w1ald): tag = the commit's first 12 hex digits, message = the full SHA
# and the run. The promote job and the staleness check read the tag back; a dirty tree is marked.
sha="$(git rev-parse HEAD)"
git -C ../../.. diff --quiet HEAD 2>/dev/null || sha="${sha}-dirty"
# CMUX_DEPLOY_CHIEF_OFF=1 (backend.yml target=chief-off): the Chief brain's off switch on production. The
# same code (no Durable Object lifecycle change) with CHIEF_BRAIN_ENABLED "0", so brain and hand routes
# answer 404 and wakes stop. `prod-promote.ts rollback` turns it on again (the previous version).
off=()
off_note=""
if [ "${CMUX_DEPLOY_CHIEF_OFF:-}" = 1 ]; then
  { [ "$env_name" = production ] && [ "${CMUX_RELEASE_PROMOTE:-}" = 1 ]; } || { echo "CMUX_DEPLOY_CHIEF_OFF is for the production off switch only" >&2; exit 2; }
  off=(--var "CHIEF_BRAIN_ENABLED:0")
  off_note=" chief-off"
fi
tag=(--tag "${sha:0:12}" --message "source ${sha}${off_note} ${GITHUB_RUN_ID:+run ${GITHUB_RUN_ID}}")
if [ -n "$no_secrets" ]; then
  ./node_modules/.bin/wrangler deploy "${config[@]}" --env "$env_name" "${extra[@]}" "${off[@]}" "${tag[@]}"
else
  ./node_modules/.bin/wrangler deploy "${config[@]}" --env "$env_name" "${extra[@]}" "${off[@]}" "${tag[@]}" --secrets-file "$secrets"
fi
# The front Worker (wrangler.front.jsonc, src/front.ts): the small Worker for the root, the wire ticket and the
# wire sockets; it reaches this Worker over a service binding and binds its Durable Objects by script_name (no
# class, migration or data moves). It is deployed after this Worker so its bindings resolve, and it owns the API's
# public hostname (front-config.ts FRONT_ROUTES). It gets the same secrets file as this Worker; a front without
# JWT_PRIVATE_JWK and STACK_SECRET_SERVER_KEY serves only the root and passes the rest on (src/front.ts frontServes),
# so a deploy that sends no secrets never changes an answer. Previews have no front.
case "$target" in
  preview-*) ;;
  *)
    bun scripts/front-config.ts --check
    if [ -n "$no_secrets" ]; then
      ./node_modules/.bin/wrangler deploy --config wrangler.front.jsonc --env "$env_name" "${tag[@]}"
    else
      ./node_modules/.bin/wrangler deploy --config wrangler.front.jsonc --env "$env_name" "${tag[@]}" --secrets-file "$secrets"
    fi ;;
esac
if [ -n "$worker" ] && [ "${CMUX_RELEASE_VERIFY_STEP:-}" != 1 ]; then
  bun "$rails" verify --worker "$worker" --url "$origin" --routes release-smoke.json --previous-file "$previous" \
    --changed-since "${CMUX_RELEASE_CHANGED_SINCE:-}" --source-dir . --wrangler ./node_modules/.bin/wrangler
fi
