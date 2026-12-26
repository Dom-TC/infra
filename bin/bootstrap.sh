#!/usr/bin/env bash
#
# Prepare a fresh Ubuntu server to run stacks from the infra repo.
# Works on any provider, and is safe to run again.
#
#   scp bin/bootstrap.sh root@<ip>:
#   ssh -t root@<ip> bash bootstrap.sh <host> <admin-user>
#
#   <host>        becomes the hostname, and must match a folder in hosts/
#   <admin-user>  your own login; must be allowed by your Tailscale SSH rules
#
# It asks for a password for the admin user (used for sudo and the provider's
# recovery console) and a Tailscale auth key. The auth key should be single-use
# and carry the server's tag.
#
# Set up a firewall at the provider first. Once you can log in over Tailscale,
# turn on UFW as a second layer:
#
#   sudo bash /opt/infra/bin/bootstrap.sh lockdown

set -euo pipefail

TIMEZONE=Europe/London
# Automatic reboots happen at a random minute in this hour, picked on the
# first run and kept after that, so servers don't all reboot together
REBOOT_HOUR=04
SWAP_SIZE=2G

SOPS_VERSION=v3.13.3
# shellcheck disable=SC2034  # looked up by name in install_sops
SOPS_SHA256_amd64=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
# shellcheck disable=SC2034
SOPS_SHA256_arm64=53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77

# Ubuntu's own age is too old to create post-quantum keys
AGE_VERSION=v1.4.0
# shellcheck disable=SC2034  # looked up by name in install_age
AGE_SHA256_amd64=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
# shellcheck disable=SC2034
AGE_SHA256_arm64=2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436

REPO_URL=https://github.com/Dom-TC/infra.git
REPO_DIR=/opt/infra
DEPLOY_SCRIPT=$REPO_DIR/bin/deploy
AGE_KEY=/etc/sops/age/keys.txt

export DEBIAN_FRONTEND=noninteractive
# needrestart repeats its report after every install; the summary says when a
# reboot is needed instead
export NEEDRESTART_SUSPEND=1

step() { printf '\n==> %s\n' "$*"; }
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}
# apt-get without prompts: waits up to 5 minutes if another process holds the
# apt lock, and keeps existing config files when a package ships a new version
apt_get() {
  apt-get -y -o DPkg::Lock::Timeout=300 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# 1. Packages, hostname, timezone -------------------------------------------

update_system() {
  step "Updating packages"
  # Let the provider's first-boot setup finish so it doesn't hold the apt lock
  if command -v cloud-init >/dev/null; then
    cloud-init status --wait >/dev/null || true
  fi
  # apt-get update only warns when it can't reach the mirrors, so check first
  curl -fsS -m 10 -o /dev/null https://github.com ||
    die "no internet access: check DNS, and that the provider firewall allows outbound traffic"
  apt_get update
  apt_get full-upgrade
  apt_get install ca-certificates curl git jq sudo openssh-server unattended-upgrades zsh sqlite3 rsync
}

set_identity() {
  step "Setting hostname to $HOST"
  # Stop cloud-init restoring the provider's hostname on reboot
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    echo 'preserve_hostname: true' >/etc/cloud/cloud.cfg.d/99-hostname.cfg
  fi
  hostnamectl set-hostname "$HOST"
  # 127.0.1.1 is the Debian/Ubuntu convention for a machine's own name;
  # 127.0.0.1 stays as localhost
  grep -qE "^127\.0\.1\.1[[:space:]]+$HOST\$" /etc/hosts ||
    echo "127.0.1.1 $HOST" >>/etc/hosts
  timedatectl set-timezone "$TIMEZONE"
}

# Headroom for building Caddy on a small server
add_swap() {
  step "Adding $SWAP_SIZE of swap"
  if [[ ! -f /swapfile ]]; then
    install -m 0600 /dev/null /swapfile
    fallocate -l "$SWAP_SIZE" /swapfile
    mkswap /swapfile >/dev/null
  fi
  grep -q '^/swapfile ' /etc/fstab ||
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  grep -qx /swapfile <<<"$(swapon --show=NAME --noheadings)" || swapon /swapfile
}

# 2. Users ------------------------------------------------------------------

create_users() {
  step "Creating users: $ADMIN, deploy, ci"
  local user
  for user in "$ADMIN" deploy ci; do
    id "$user" &>/dev/null || useradd --create-home --shell /usr/bin/zsh "$user"
  done
  usermod -aG sudo "$ADMIN"

  # An empty .zshrc stops zsh's first-login setup menu. These are expected to be replaced later by chezmoi for my dotfiles.
  local home
  for user in "$ADMIN" deploy ci; do
    home=$(getent passwd "$user" | cut -d: -f6)
    [[ -e $home/.zshrc ]] || install -m 0644 -o "$user" -g "$user" /dev/null "$home/.zshrc"
  done

  if [[ $(passwd -S "$ADMIN" | awk '{print $2}') != P ]]; then
    echo "Choose a password for $ADMIN (for sudo and the recovery console):"
    passwd "$ADMIN"
  fi

  # ci may run the deploy script as deploy, and nothing else
  local tmp
  tmp=$(mktemp)
  echo "ci ALL=(deploy) NOPASSWD: $DEPLOY_SCRIPT" >"$tmp"
  visudo -cqf "$tmp" || die "generated sudoers file is invalid"
  install -m 0440 "$tmp" /etc/sudoers.d/ci-deploy
  rm -f "$tmp"
}

harden_sshd() {
  step "Restricting OpenSSH to keys, with no root login"
  local home keys
  home=$(getent passwd "$ADMIN" | cut -d: -f6)
  keys=$home/.ssh/authorized_keys

  # Keep a way in: the admin user gets the key you connected with
  if [[ ! -s $keys ]]; then
    [[ -s /root/.ssh/authorized_keys ]] ||
      die "no SSH key found for root or $ADMIN, so refusing to lock down SSH"
    install -d -m 0700 -o "$ADMIN" -g "$ADMIN" "$home/.ssh"
    install -m 0600 -o "$ADMIN" -g "$ADMIN" /root/.ssh/authorized_keys "$keys"
  fi

  # The first value wins in sshd, so this must sort before cloud-init's file
  cat >/etc/ssh/sshd_config.d/00-infra.conf <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
  mkdir -p /run/sshd
  sshd -t || die "sshd config is invalid; not restarting it"
  systemctl restart ssh
}

# 3. Tailscale --------------------------------------------------------------

install_tailscale() {
  step "Installing Tailscale"
  if ! command -v tailscale >/dev/null; then
    local installer
    installer=$(mktemp)
    curl -fsSL https://tailscale.com/install.sh -o "$installer"
    sh "$installer"
    rm -f "$installer"
  fi

  if tailscale status &>/dev/null; then
    echo "Already connected"
  else
    local key keyfile
    read -rsp "Tailscale auth key: " key
    echo
    [[ -n $key ]] || die "no auth key given"
    # Pass it by file so it never shows in the process list
    keyfile=$(mktemp)
    printf '%s' "$key" >"$keyfile"
    # accept-dns=false: Pi-hole runs on one of these servers, so they must not
    # depend on it for DNS
    if ! tailscale up --ssh --accept-dns=false --hostname="$HOST" \
      --auth-key="file:$keyfile"; then
      rm -f "$keyfile"
      die "could not join the tailnet"
    fi
    rm -f "$keyfile"
  fi
  tailscale set --auto-update --accept-dns=false
}

# 4. Automatic updates ------------------------------------------------------

configure_updates() {
  step "Configuring automatic updates and reboots"
  local conf=/etc/apt/apt.conf.d/52infra-upgrades
  REBOOT_TIME=$(sed -n 's/.*Automatic-Reboot-Time "\([0-9:]*\)".*/\1/p' "$conf" 2>/dev/null || true)
  if [[ -z $REBOOT_TIME ]]; then
    REBOOT_TIME=$(printf '%02d:%02d' "$((10#$REBOOT_HOUR))" "$((RANDOM % 60))")
  fi
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  # Adds to Ubuntu's defaults in 50unattended-upgrades.
  # ${distro_codename} is filled in by unattended-upgrades, not by this script.
  cat >"$conf" <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "Docker:${distro_codename}";
};
Unattended-Upgrade::Automatic-Reboot "true";
EOF
  echo "Unattended-Upgrade::Automatic-Reboot-Time \"$REBOOT_TIME\";" >>"$conf"
}

# 5. Docker -----------------------------------------------------------------

# - The "local" log driver rotates logs and still works with `docker logs`.
# - Ports published without an address only listen on this machine. Docker
#   bypasses UFW, so this stops "8080:80" from being open to the internet.
#   Anything meant to be public has to say so: "0.0.0.0:443:443".
configure_docker() {
  local tmp
  tmp=$(mktemp)
  cat >"$tmp" <<'EOF'
{
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "5" },
  "ip": "127.0.0.1",
  "default-network-opts": {
    "bridge": { "com.docker.network.bridge.host_binding_ipv4": "127.0.0.1" }
  }
}
EOF
  if ! cmp -s "$tmp" /etc/docker/daemon.json; then
    dockerd --validate --config-file "$tmp" >/dev/null || die "Docker config is invalid"
    install -D -m 0644 "$tmp" /etc/docker/daemon.json
    systemctl restart docker
  fi
  rm -f "$tmp"
}

install_docker() {
  step "Installing Docker"
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $CODENAME
Components: stable
Architectures: $ARCH
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt_get update
  apt_get install docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  configure_docker

  # Membership of this group is equivalent to root
  usermod -aG docker deploy
}

# 6. SOPS and this server's age key -----------------------------------------

install_age() {
  step "Installing age $AGE_VERSION"
  local sum_var="AGE_SHA256_$ARCH" tmp
  if [[ $(/usr/local/bin/age-keygen --version 2>/dev/null) != "$AGE_VERSION" ]]; then
    tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/age.tar.gz" \
      "https://github.com/FiloSottile/age/releases/download/$AGE_VERSION/age-$AGE_VERSION-linux-$ARCH.tar.gz"
    echo "${!sum_var}  $tmp/age.tar.gz" | sha256sum -c --status || die "age checksum mismatch"
    tar -xzf "$tmp/age.tar.gz" -C "$tmp"
    install -m 0755 "$tmp/age/age" "$tmp/age/age-keygen" /usr/local/bin/
    rm -rf "$tmp"
  fi
}

install_sops() {
  step "Installing SOPS $SOPS_VERSION"
  local sum_var="SOPS_SHA256_$ARCH" tmp
  # Some sha256sum builds print "FAILED open or read" even with --status, so
  # check the file is there first
  if ! { [[ -x /usr/local/bin/sops ]] &&
    echo "${!sum_var}  /usr/local/bin/sops" | sha256sum -c --status &>/dev/null; }; then
    tmp=$(mktemp)
    curl -fsSL -o "$tmp" \
      "https://github.com/getsops/sops/releases/download/$SOPS_VERSION/sops-$SOPS_VERSION.linux.$ARCH"
    echo "${!sum_var}  $tmp" | sha256sum -c --status || die "SOPS checksum mismatch"
    install -m 0755 "$tmp" /usr/local/bin/sops
    rm -f "$tmp"
  fi

  # Never replaced: a new key couldn't read secrets encrypted to the old one
  install -d -m 0750 -o root -g deploy /etc/sops /etc/sops/age
  if [[ ! -s $AGE_KEY ]]; then
    (
      umask 077
      age-keygen -pq -o "$AGE_KEY" 2>/dev/null
    )
  fi
  chown root:deploy "$AGE_KEY"
  chmod 0640 "$AGE_KEY"
}

# 7. The infra repo ---------------------------------------------------------

clone_repo() {
  step "Cloning $REPO_URL"
  install -d -m 0755 -o deploy -g deploy "$REPO_DIR"

  # Let other users run read-only git commands in a folder owned by deploy
  grep -qxF "$REPO_DIR" <<<"$(git config --system --get-all safe.directory 2>/dev/null)" ||
    git config --system --add safe.directory "$REPO_DIR"

  if [[ -d $REPO_DIR/.git ]]; then
    echo "Already cloned; bin/deploy keeps it up to date"
  elif ! sudo -u deploy env GIT_TERMINAL_PROMPT=0 git clone -q "$REPO_URL" "$REPO_DIR"; then
    # The server is still usable, so finish and say what's missing
    CLONE_FAILED=1
    echo "Could not clone it. Is the repo public yet?" >&2
  fi
}

summary() {
  step "Done"
  cat <<EOF
Host:            $HOST
Tailscale IP:    $(tailscale ip -4)
Reboots at:      $REBOOT_TIME, when an update needs one
Age public key:  $(age-keygen -y "$AGE_KEY")

Keep this session open. In another terminal, check you can get in with:
  ssh $ADMIN@$HOST
and that 'sudo -v' accepts your password. Only then close port 22 at the provider,
and run 'sudo bash $REPO_DIR/bin/bootstrap.sh lockdown' to turn on UFW.

To let this server read its secrets, add the age public key above to .sops.yaml,
run 'sops updatekeys' on this host's *.sops.env files, then commit and push.
EOF
  if [[ -n $CLONE_FAILED ]]; then
    printf '\nThe infra repo was NOT cloned. Fix that, then run this script again.\n'
  fi
  if [[ -z $CLONE_FAILED && ! -d $REPO_DIR/hosts/$HOST ]]; then
    printf '\nThere is no hosts/%s folder in the infra repo, so nothing will be deployed here.\n' "$HOST"
  fi
  if [[ -f /run/reboot-required ]]; then
    printf '\nA reboot is needed to finish the updates.\n'
  fi
}

# Run separately, after checking Tailscale SSH works: it closes port 22 to the
# internet. The same rules suit every server, because Docker's published ports
# bypass UFW. That means the public Caddy needs no rule here, and also that UFW
# can't protect containers: the provider's firewall and Docker's localhost
# default do that.
lockdown() {
  step "Turning on UFW"
  if ! ip link show tailscale0 &>/dev/null || ! tailscale ip -4 &>/dev/null; then
    die "Tailscale isn't connected, so this could lock you out"
  fi
  apt_get install ufw
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow in on tailscale0 comment 'Tailscale'
  ufw --force enable
  ufw status verbose
}

# Delete the copy that was scp'd over, so the repo's copy is the only one left
# to run. Kept if the clone failed, since it's needed to run again. Bash holds
# the file open, so removing it mid-run is safe.
remove_self() {
  [[ -z $CLONE_FAILED ]] || return 0
  local self
  self=$(realpath "${BASH_SOURCE[0]}")
  [[ $self == "$REPO_DIR"/* ]] && return 0
  rm -f "$self"
  printf '\nRemoved %s; use %s/bin/bootstrap.sh from now on.\n' "$self" "$REPO_DIR"
}

CLONE_FAILED=""

main() {
  if [[ $# -eq 1 && $1 == lockdown ]]; then
    [[ $EUID -eq 0 ]] || die "run this as root"
    lockdown
    return
  fi
  [[ $# -eq 2 ]] || die "usage: bootstrap.sh <host> <admin-user> | lockdown"
  HOST=$1 ADMIN=$2
  [[ $EUID -eq 0 ]] || die "run this as root"
  [[ -t 0 ]] || die "needs a terminal for the prompts; use 'ssh -t'"
  [[ $HOST =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "invalid host name: $HOST"
  [[ $ADMIN =~ ^[a-z][a-z0-9-]*$ ]] || die "invalid user name: $ADMIN"
  case $ADMIN in
    root | deploy | ci) die "choose a personal user name, not '$ADMIN'" ;;
  esac

  # shellcheck source=/dev/null
  . /etc/os-release
  [[ $ID == ubuntu ]] || die "this script expects Ubuntu, not $ID"
  CODENAME=$VERSION_CODENAME
  ARCH=$(dpkg --print-architecture)
  [[ $ARCH == amd64 || $ARCH == arm64 ]] || die "unsupported architecture: $ARCH"

  update_system
  set_identity
  add_swap
  create_users
  harden_sshd
  install_tailscale
  configure_updates
  install_docker
  install_age
  install_sops
  clone_repo
  summary
  remove_self
}

main "$@"
