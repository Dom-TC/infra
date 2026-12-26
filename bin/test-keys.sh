#!/usr/bin/env bash
#
# Check that the age keys in .sops.yaml really work: for each host, encrypt a
# test value with that host's creation rule, then decrypt it with your personal
# key here and with the server's key on the server.
#
#   bin/test-keys.sh            every host with a rule in .sops.yaml
#   bin/test-keys.sh internal   only these hosts
#
# Run it after adding or changing a key. A key with a typo fails to encrypt; a
# valid key for the wrong machine only shows up when a decrypt fails.
#
# Your personal key must be available to sops, through SOPS_AGE_KEY_FILE,
# SOPS_AGE_KEY_CMD or sops' default key file. On the server it decrypts as the
# deploy user, as bin/deploy will, so it asks for your sudo password.
# SSH_USER sets the login to use (default: your local user name).

set -euo pipefail

SSH_USER=${SSH_USER:-$USER}
SERVER_KEY=/etc/sops/age/keys.txt

cd "$(dirname "$0")/.."
[[ -f .sops.yaml ]] || {
  echo "Error: no .sops.yaml in $PWD" >&2
  exit 1
}
command -v sops >/dev/null || {
  echo "Error: sops is not installed" >&2
  exit 1
}

if [[ $# -gt 0 ]]; then
  hosts=("$@")
else
  # Rules are written as path_regex: hosts/<host>/...
  read -ra hosts <<<"$(grep -oE 'hosts/[a-z0-9-]+/' .sops.yaml | cut -d/ -f2 | sort -u | tr '\n' ' ')"
  [[ ${#hosts[@]} -gt 0 ]] || {
    echo "Error: no hosts/<host>/ rules in .sops.yaml" >&2
    exit 1
  }
fi

failed=0
pass() { printf '  ok    %s\n' "$*"; }
fail() {
  printf '  FAIL  %s\n' "$*"
  failed=1
}

for host in "${hosts[@]}"; do
  printf '\n%s\n' "$host"
  value=$(openssl rand -hex 16)
  expected="KEY_TEST=$value"

  # The file name picks the creation rule; nothing is written to disk
  if ! encrypted=$(printf '%s\n' "$expected" |
    sops encrypt --filename-override "hosts/$host/key-test.sops.env"); then
    fail "encrypt: check the keys in this host's rule in .sops.yaml"
    continue
  fi
  pass "encrypted with the keys in .sops.yaml"

  if [[ $(printf '%s\n' "$encrypted" |
    sops decrypt --input-type dotenv --output-type dotenv 2>/dev/null) == "$expected" ]]; then
    pass "decrypted here with your personal key"
  else
    fail "decrypt here: your personal key is missing from the rule, or sops can't find it"
  fi

  # Sent as an argument rather than on stdin, so that ssh -t leaves the
  # terminal free for sudo's password prompt
  b64=$(printf '%s\n' "$encrypted" | base64 | tr -d '\n')
  prompt="  sudo password for $SSH_USER on $host: "
  remote="printf %s '$b64' | base64 -d |
    sudo -p '$prompt' -u deploy env SOPS_AGE_KEY_FILE=$SERVER_KEY sops decrypt --input-type dotenv --output-type dotenv |
    grep -qxF '$expected'"
  if ssh -t -o ConnectTimeout=10 -o LogLevel=ERROR "$SSH_USER@$host" "$remote"; then
    pass "decrypted on $host as deploy with $SERVER_KEY"
  else
    fail "decrypt on $host: the server's key is missing from the rule or wrong, or $host is unreachable"
  fi
done

echo
if [[ $failed -ne 0 ]]; then
  echo "Some checks failed."
  exit 1
fi
echo "All keys work."
