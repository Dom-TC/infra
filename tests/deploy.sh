#!/usr/bin/env bash
#
# Tests for bin/deploy. Each case builds a throwaway "GitHub" repo and a server
# clone of it, then runs the real script with fake docker, sops, hostname and
# logger commands, which record what they were asked to do.
#
#   tests/deploy.sh
#
# Needs git, jq and flock. Runs on macOS's Bash 3.2 as well as Linux.

set -uo pipefail

SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/bin/deploy
PLANTED=planted-secret-value-7f3a
PASSES=0
FAILURES=0
T="" ORIGIN="" DEV="" SERVER="" FAKE="" STATE="" OUT="" RC=0

# Keep the test repos away from the user's own Git settings and hooks
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

# --- Fakes -----------------------------------------------------------------

write_fakes() {
  mkdir -p "$FAKE"

  cat >"$FAKE/hostname" <<'EOF'
#!/usr/bin/env bash
echo "${FAKE_HOST:-testhost}"
EOF

  cat >"$FAKE/logger" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$STATE/logger"
EOF

  # Prints the secret on success, and also on failure (to stderr), so the
  # tests can check the script never repeats it
  cat >"$FAKE/sops" <<'EOF'
#!/usr/bin/env bash
echo "sops $*" >>"$STATE/calls"
if [[ ${FAKE_SOPS_FAIL:-} == 1 ]]; then
  echo "no key could decrypt TOKEN=$PLANTED" >&2
  exit 1
fi
echo "TOKEN=$PLANTED"
EOF

  # Understands just enough of docker and docker compose for bin/deploy.
  # FAKE_FAIL="up:alpha exec:proxy" makes those commands fail for those stacks.
  cat >"$FAKE/docker" <<'EOF'
#!/usr/bin/env bash
log() { echo "$*" >>"$STATE/calls"; }

case "$1 $2" in
  "network inspect") [[ -f $STATE/edge ]]; exit ;;
  "network create") log "network create $3"; touch "$STATE/edge"; exit 0 ;;
  "image prune" | "builder prune") log "$*"; exit 0 ;;
esac
# docker run ... -v <stack dir>:/target <image> sh -c <script> sh /target/<rel> <owner>
if [[ $1 == run ]]; then
  src=""
  while [[ $# -gt 0 ]]; do
    [[ $1 == -v ]] && src=${2%%:*}
    [[ $1 == sh && $2 == -c ]] && break
    shift
  done
  rel=${5#/target/} owner=$6
  [[ " ${FAKE_FAIL:-} " == *" run:${src##*/} "* ]] && exit 1
  mkdir -p "$src/$rel"
  log "folder $src/$rel $owner"
  exit 0
fi
[[ $1 == compose ]] || { echo "fake docker: unexpected: $*" >&2; exit 99; }
shift

project="" file="" profile=""
while [[ $1 == -* ]]; do
  case $1 in
    --project-directory) project=$2; shift 2 ;;
    -f) file=$2; shift 2 ;;
    --profile) profile=$2; shift 2 ;;
    *) echo "fake docker: unexpected option $1" >&2; exit 99 ;;
  esac
done
cmd=$1
shift
stack=${project##*/}
if [[ $file == - ]]; then content=$(cat); else content=$(cat "$file"); fi

services() {
  awk -v profile="$profile" '
    /^[^ #]/ { in_services = ($0 ~ /^services:/); next }
    in_services && /^  [a-z0-9-]+:/ { flush(); name = $1; sub(":", "", name); hidden = 0; next }
    in_services && /profiles:/ { if (profile == "") hidden = 1 }
    function flush() { if (name != "" && !hidden) print name; name = "" }
    END { flush() }
  ' <<<"$content"
}

if [[ $cmd == config ]]; then
  grep -q '# fake: invalid' <<<"$content" && exit 1
  if [[ ${1:-} == --services ]]; then services; exit 0; fi
  # A cut-down `config --format json`, including a resolved secret
  secret=""
  [[ -f $project/secrets.env ]] && secret=$(cat "$project/secrets.env")
  binds=$(grep -oE -- '- "?/[^:"]+:' <<<"$content" | sed -E 's/^- "?//; s/:$//' | jq -R . | jq -s .)
  user=$(sed -nE 's/^ +user: "?([^"]*)"?$/\1/p' <<<"$content" | head -1)
  timeout=$(grep -oE 'wait-timeout: [0-9a-z]+' <<<"$content" | awk '{print $2}')
  jq -n --argjson binds "$binds" --arg secret "$secret" --arg timeout "$timeout" --arg user "$user" \
    --argjson build "$(grep -qE '^ +build:' <<<"$content" && echo true || echo false)" '
    {services: {app: ({volumes: [$binds[] | {type: "bind", source: .}],
                       environment: {TOKEN: $secret}}
                      + (if $build then {build: {context: "."}} else {} end)
                      + (if $user != "" then {user: $user} else {} end))}}
    + (if $timeout != "" then {"x-deploy": {"wait-timeout": (if ($timeout | test("^[0-9]+$")) then ($timeout | tonumber) else $timeout end)}} else {} end)'
  exit 0
fi

log "compose $stack $cmd $*"
[[ " ${FAKE_FAIL:-} " == *" $cmd:$stack "* ]] && { echo "fake $cmd failed for $stack" >&2; exit 1; }
exit 0
EOF

  chmod +x "$FAKE"/*
}

# --- Setup -----------------------------------------------------------------

setup() {
  T=$(mktemp -d)
  ORIGIN=$T/origin.git DEV=$T/dev SERVER=$T/server FAKE=$T/fake STATE=$T/state OUT=$T/out
  mkdir -p "$STATE" "$T/srv/alpha/data" "$T/srv/beta/data"
  touch "$STATE/calls" "$STATE/logger"
  export STATE PLANTED
  unset FAKE_FAIL FAKE_SOPS_FAIL FAKE_HOST
  write_fakes

  git init -q --bare -b main "$ORIGIN"
  git clone -q "$ORIGIN" "$DEV" 2>/dev/null
  mkdir -p "$DEV/bin"
  # Data lives under $T/srv instead of /srv
  sed "s|^SRV_DIR=/srv |SRV_DIR=$T/srv |" "$SCRIPT" >"$DEV/bin/deploy"
  chmod +x "$DEV/bin/deploy"
  cp "$(dirname "$SCRIPT")/../.gitignore" "$DEV/.gitignore"

  stack alpha <<EOF
name: alpha
services:
  app:
    image: example/alpha:1
    env_file: [config.env]
    volumes:
      - $T/srv/alpha/data:/data
      - ./config:/config
EOF
  echo "LOG_LEVEL=info" >"$DEV/hosts/testhost/alpha/config.env"
  mkdir -p "$DEV/hosts/testhost/alpha/config"
  echo "a=1" >"$DEV/hosts/testhost/alpha/config/app.conf"

  stack beta <<EOF
name: beta
services:
  app:
    image: example/beta:1
    env_file: [secrets.env]
    volumes:
      - $T/srv/beta/data:/data
EOF
  echo "TOKEN=ENC[...]" >"$DEV/hosts/testhost/beta/secrets.sops.env"

  commit "initial"
  git clone -q "$ORIGIN" "$SERVER" 2>/dev/null
}

teardown() { rm -rf "$T"; }

# Writes hosts/testhost/<name>/compose.yaml from stdin
stack() {
  mkdir -p "$DEV/hosts/testhost/$1"
  cat >"$DEV/hosts/testhost/$1/compose.yaml"
}

commit() {
  git -C "$DEV" add -A
  git -C "$DEV" commit -qm "$1"
  git -C "$DEV" push -q origin main 2>/dev/null
}

deploy() {
  : >"$STATE/calls"
  PATH="$FAKE:$PATH" "$SERVER/bin/deploy" "$@" >"$OUT" 2>&1
  RC=$?
}

# --- Assertions ------------------------------------------------------------

CASE=""
ok() { PASSES=$((PASSES + 1)); }
bad() {
  FAILURES=$((FAILURES + 1))
  printf '  FAIL [%s] %s\n' "$CASE" "$*"
  sed 's/^/      | /' "$OUT"
}
rc_is() { if [[ $RC -eq $1 ]]; then ok; else bad "exit code $RC, expected $1"; fi; }
says() { if grep -qF -- "$1" "$OUT"; then ok; else bad "output lacks: $1"; fi; }
called() { if grep -qF -- "$1" "$STATE/calls"; then ok; else bad "no call matching: $1"; fi; }
not_called() { if grep -qF -- "$1" "$STATE/calls"; then bad "unexpected call: $1"; else ok; fi; }
ref_is_head() {
  if [[ $(git -C "$SERVER" rev-parse -q --verify "refs/deployed/$1") == $(git -C "$SERVER" rev-parse origin/main) ]]; then ok; else bad "refs/deployed/$1 isn't at origin/main"; fi
}
no_ref() { if git -C "$SERVER" rev-parse -q --verify "refs/deployed/$1" >/dev/null; then bad "refs/deployed/$1 exists"; else ok; fi; }
no_secret_leaked() {
  if grep -qF "$PLANTED" "$OUT" "$STATE/logger"; then bad "the secret value was printed"; else ok; fi
}
# The line number of the first call matching $1
call_line() { grep -nF -- "$1" "$STATE/calls" | head -1 | cut -d: -f1; }

run_case() {
  CASE=$1
  setup
  "$1"
  teardown
}

# --- Cases -----------------------------------------------------------------

first_run_deploys_everything() {
  deploy
  rc_is 0
  says "==> alpha: not deployed before"
  says "==> beta: not deployed before"
  called "compose alpha up -d --wait --wait-timeout 180 --remove-orphans"
  not_called "--force-recreate"
  called "network create edge"
  called "image prune -af --filter until=168h"
  called "builder prune -f --filter until=168h"
  ref_is_head alpha
  ref_is_head beta
  if grep -qF "deployed=alpha,beta failed=none" "$STATE/logger"; then ok; else bad "journald summary missing"; fi
}

nothing_changed() {
  deploy
  deploy
  rc_is 0
  says "Nothing to deploy"
  not_called "compose alpha"
  not_called "compose beta"
  called "image prune"
}

only_the_changed_stack() {
  deploy
  sed -i.bak 's/alpha:1/alpha:2/' "$DEV/hosts/testhost/alpha/compose.yaml" && rm "$DEV/hosts/testhost/alpha/compose.yaml.bak"
  commit "bump alpha"
  deploy
  rc_is 0
  says "==> alpha: changed since"
  says "    compose.yaml"
  called "compose alpha up"
  not_called "compose beta"
  not_called "--force-recreate"
}

config_change_recreates() {
  deploy
  echo "a=2" >"$DEV/hosts/testhost/alpha/config/app.conf"
  commit "alpha config"
  deploy
  rc_is 0
  called "compose alpha up -d --wait --wait-timeout 180 --remove-orphans --force-recreate"
}

env_change_does_not_recreate() {
  deploy
  echo "LOG_LEVEL=debug" >"$DEV/hosts/testhost/alpha/config.env"
  echo "TOKEN=ENC[changed]" >"$DEV/hosts/testhost/beta/secrets.sops.env"
  commit "settings"
  deploy
  rc_is 0
  called "compose alpha up"
  called "compose beta up"
  not_called "--force-recreate"
}

failure_is_retried() {
  FAKE_FAIL="up:alpha" deploy
  rc_is 1
  says "FAILED: the containers didn't all start"
  says "Failed:   alpha"
  no_ref alpha
  ref_is_head beta
  deploy
  rc_is 0
  called "compose alpha up"
  not_called "compose beta up"
  ref_is_head alpha
}

failure_does_not_stop_others() {
  FAKE_FAIL="pull:alpha" deploy
  rc_is 1
  says "FAILED: could not pull the images"
  not_called "compose alpha up"
  called "compose beta up"
  ref_is_head beta
}

forced_redeploy() {
  deploy
  deploy alpha
  rc_is 0
  says "==> alpha: redeploy requested"
  called "compose alpha up -d --wait --wait-timeout 180 --remove-orphans --force-recreate"
  not_called "compose beta"
}

bad_arguments() {
  local arg
  for arg in Alpha ../x "a b" --bogus nosuch; do
    deploy "$arg"
    rc_is 2
    not_called "compose"
  done
  deploy nosuch
  says "there is no stack called nosuch on testhost"
}

unknown_host() {
  FAKE_HOST=otherhost deploy
  rc_is 2
  says "there is no hosts/otherhost folder"
}

revproxy_reloads_and_goes_last() {
  stack aaa-proxy <<'EOF'
name: aaa-proxy
services:
  revproxy:
    image: caddy:2
    volumes:
      - ./config:/etc/caddy
EOF
  mkdir -p "$DEV/hosts/testhost/aaa-proxy/config"
  echo ":80" >"$DEV/hosts/testhost/aaa-proxy/config/Caddyfile"
  commit "proxy"
  deploy
  rc_is 0
  if [[ $(call_line "compose aaa-proxy up") -gt $(call_line "compose beta up") ]]; then ok; else bad "revproxy didn't go last"; fi
  called "compose aaa-proxy exec -T revproxy caddy reload --config /etc/caddy/Caddyfile"

  echo ":8080" >"$DEV/hosts/testhost/aaa-proxy/config/Caddyfile"
  commit "proxy config"
  deploy
  rc_is 0
  called "compose aaa-proxy exec -T revproxy caddy reload"
  not_called "--force-recreate"

  echo ":9090" >"$DEV/hosts/testhost/aaa-proxy/config/Caddyfile"
  commit "bad proxy config"
  local before
  before=$(git -C "$SERVER" rev-parse refs/deployed/aaa-proxy)
  FAKE_FAIL="exec:aaa-proxy" deploy
  rc_is 1
  says "Caddy rejected the config"
  if [[ $(git -C "$SERVER" rev-parse refs/deployed/aaa-proxy) == "$before" ]]; then ok; else bad "ref moved after a rejected config"; fi
}

two_revproxies() {
  local name
  for name in p1 p2; do
    stack "$name" <<EOF
name: $name
services:
  revproxy:
    image: caddy:2
EOF
  done
  commit "two proxies"
  deploy
  rc_is 2
  says "both p1 and p2 have a revproxy service"
}

migration() {
  stack gamma <<'EOF'
name: gamma
services:
  app:
    image: example/gamma:1
  migrate:
    image: example/gamma:1
    profiles: [migrate]
EOF
  commit "gamma"
  deploy
  rc_is 0
  if [[ $(call_line "compose gamma run --rm -T migrate") -lt $(call_line "compose gamma up") ]]; then ok; else bad "migration didn't run before up"; fi
  not_called "compose alpha run"

  deploy gamma
  FAKE_FAIL="run:gamma" deploy gamma
  rc_is 1
  says "the migration failed"
  not_called "compose gamma up"
}

missing_key() {
  FAKE_SOPS_FAIL=1 deploy
  rc_is 1
  says "could not decrypt secrets.sops.env"
  not_called "compose beta"
  if [[ ! -e $SERVER/hosts/testhost/beta/secrets.env ]]; then ok; else bad "secrets.env was written"; fi
  ref_is_head alpha
  no_secret_leaked
}

secrets_file() {
  deploy
  local f=$SERVER/hosts/testhost/beta/secrets.env
  if [[ $(cat "$f") == "TOKEN=$PLANTED" ]]; then ok; else bad "secrets.env has the wrong contents"; fi
  if [[ -n $(find "$f" -perm 600) ]]; then ok; else bad "secrets.env isn't mode 600"; fi
  if [[ -z $(git -C "$SERVER" status --porcelain) ]]; then ok; else bad "secrets.env isn't ignored by Git"; fi
  no_secret_leaked

  git -C "$DEV" rm -q hosts/testhost/beta/secrets.sops.env
  commit "beta has no secrets now"
  deploy
  if [[ ! -e $f ]]; then ok; else bad "secrets.env wasn't removed with secrets.sops.env"; fi
}

creates_missing_folders() {
  rmdir "$T/srv/alpha/data"
  deploy
  rc_is 0
  says "creating $T/srv/alpha/data, owned by 0:0"
  called "folder $T/srv/alpha/data 0:0"
  if [[ -d $T/srv/alpha/data ]]; then ok; else bad "the folder wasn't created"; fi
  not_called "folder $T/srv/beta"
  ref_is_head alpha
}

folder_owner_from_user() {
  stack gamma <<EOF
name: gamma
services:
  app:
    image: example/gamma:1
    user: "10001:10001"
    volumes:
      - $T/srv/gamma/caddy/data:/data
EOF
  commit "gamma"
  deploy
  rc_is 0
  called "folder $T/srv/gamma/caddy/data 10001:10001"
  ref_is_head gamma
}

user_must_be_numeric() {
  stack gamma <<EOF
name: gamma
services:
  app:
    image: example/gamma:1
    user: nobody
    volumes:
      - $T/srv/gamma/data:/data
EOF
  commit "gamma"
  deploy
  rc_is 1
  says "must be a numeric ID"
  not_called "folder $T/"
  not_called "compose gamma up"
  ref_is_head alpha
}

folder_creation_fails() {
  rmdir "$T/srv/alpha/data"
  FAKE_FAIL="run:alpha" deploy
  rc_is 1
  says "could not create $T/srv/alpha/data"
  not_called "compose alpha pull"
  no_ref alpha
  ref_is_head beta
}

# Only folders inside the stack's own /srv/<stack> are created
missing_mount() {
  stack gamma <<EOF
name: gamma
services:
  app:
    image: example/gamma:1
    volumes:
      - $T/elsewhere/data:/data
      - $T/srv/gamma/../alpha/x:/x
EOF
  commit "gamma"
  deploy
  rc_is 1
  says "these paths must exist before it starts"
  says "$T/elsewhere/data"
  not_called "folder $T/"
  not_called "compose gamma pull"
  ref_is_head beta
}

invalid_compose() {
  echo "# fake: invalid" >>"$DEV/hosts/testhost/alpha/compose.yaml"
  commit "break alpha"
  deploy
  rc_is 1
  says "compose.yaml is invalid"
  not_called "compose alpha"
  ref_is_head beta
}

build_and_timeout() {
  stack delta <<'EOF'
name: delta
x-deploy:
  wait-timeout: 42
services:
  app:
    build: .
EOF
  commit "delta"
  deploy
  rc_is 0
  called "compose delta build --quiet"
  called "compose delta up -d --wait --wait-timeout 42"
  not_called "compose alpha build"
}

bad_timeout() {
  stack delta <<'EOF'
name: delta
x-deploy:
  wait-timeout: soon
services:
  app:
    image: example/delta:1
EOF
  commit "delta"
  deploy
  rc_is 0
  says "isn't a number of seconds"
  called "compose delta up -d --wait --wait-timeout 180"
}

server_edits_are_discarded() {
  deploy
  echo "edited on the server" >>"$SERVER/hosts/testhost/alpha/compose.yaml"
  echo "a=2" >"$DEV/hosts/testhost/alpha/config/app.conf"
  commit "alpha config"
  deploy
  rc_is 0
  if grep -q "edited on the server" "$SERVER/hosts/testhost/alpha/compose.yaml"; then bad "server edit survived"; else ok; fi
  if [[ -f $SERVER/hosts/testhost/beta/secrets.env ]]; then ok; else bad "ignored secrets.env was removed"; fi
}

dry_run() {
  deploy
  echo "a=2" >"$DEV/hosts/testhost/alpha/config/app.conf"
  commit "alpha config"
  local head
  head=$(git -C "$SERVER" rev-parse HEAD)
  deploy --dry-run
  rc_is 0
  says "Dry run: nothing will change"
  says "would deploy, recreating every container"
  not_called "compose alpha"
  not_called "sops"
  not_called "prune"
  if [[ $(git -C "$SERVER" rev-parse HEAD) == "$head" ]]; then ok; else bad "dry run moved the clone"; fi
  if [[ $(git -C "$SERVER" rev-parse refs/deployed/alpha) != $(git -C "$SERVER" rev-parse origin/main) ]]; then ok; else bad "dry run moved the ref"; fi
}

updates_itself_once() {
  deploy
  echo "# a harmless change" >>"$DEV/bin/deploy"
  echo "a=2" >"$DEV/hosts/testhost/alpha/config/app.conf"
  commit "change the script"
  deploy
  rc_is 0
  if [[ $(grep -c "running the new version" "$OUT") -eq 1 ]]; then ok; else bad "didn't hand over exactly once"; fi
  if [[ $(grep -c "compose alpha up" "$STATE/calls") -eq 1 ]]; then ok; else bad "alpha wasn't deployed exactly once"; fi
}

waits_for_the_lock() {
  flock "$SERVER/.git/deploy.lock" sleep 2 &
  sleep 0.5
  deploy
  wait
  rc_is 0
  says "Waiting for another deploy to finish"
  ref_is_head alpha
}

# Files can't be given to another user without root, so a fake id makes
# every file look like someone else's
wrong_owner() {
  cat >"$FAKE/id" <<'FAKE'
#!/usr/bin/env bash
if [[ $1 == -un ]]; then echo nobody-here; else echo 99999; fi
FAKE
  chmod +x "$FAKE/id"
  deploy
  rc_is 2
  says "aren't owned by nobody-here"
  says "sudo chown -R nobody-here:nobody-here"
  not_called "compose"
  no_ref alpha
}

no_secret_in_any_output() {
  deploy
  no_secret_leaked
  echo "TOKEN=ENC[changed]" >"$DEV/hosts/testhost/beta/secrets.sops.env"
  commit "rotate"
  FAKE_FAIL="up:beta" deploy
  no_secret_leaked
}

main() {
  local c
  for c in first_run_deploys_everything nothing_changed only_the_changed_stack \
    config_change_recreates env_change_does_not_recreate failure_is_retried \
    failure_does_not_stop_others forced_redeploy bad_arguments unknown_host \
    revproxy_reloads_and_goes_last two_revproxies migration missing_key secrets_file \
    creates_missing_folders folder_owner_from_user user_must_be_numeric folder_creation_fails \
    missing_mount invalid_compose build_and_timeout bad_timeout server_edits_are_discarded \
    dry_run updates_itself_once waits_for_the_lock wrong_owner no_secret_in_any_output; do
    printf '%s\n' "$c"
    run_case "$c"
  done
  printf '\n%d checks passed, %d failed\n' "$PASSES" "$FAILURES"
  [[ $FAILURES -eq 0 ]]
}

main "$@"
