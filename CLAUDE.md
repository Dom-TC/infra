# infra

Docker Compose stacks for Dom's two personal servers, `internal` and `public`.

**This repo is public.** Never commit plaintext secrets or notes about security weaknesses.

Two private, untracked files may also be here. If they exist, read them before starting work:

- `MIGRATION.md`: current state, decisions and next steps. Update it at the end of each session.
- `deploy-brief.md`: requirements for `bin/deploy` and its workflow.

## Layout

```
bin/bootstrap.sh        prepares a new Ubuntu 26.04 server
bin/deploy              deploys changed stacks, run on the server as `deploy`
bin/backup.sh           nightly restic backup of /srv to Backblaze B2, run as root
.sops.yaml              which age keys can read which secrets
hosts/<hostname>/
  backup.sops.env       B2 and restic credentials
  backup.exclude        paths to leave out of backups
  <stack>/
    compose.yaml        the only required file
    config.env          plain settings (public)
    secrets.sops.env    encrypted settings
    Dockerfile          only for images built on the server, currently just the internal Caddy
    config/             files mounted into the container
    pre-backup          executable that dumps a database before each backup
```

On a server:

- `/opt/infra`: full clone of this repo, owned by `deploy`. Stacks run directly from it.
- `/srv/<stack>`: data. Database dumps go in `/srv/<stack>/dumps`.
- `/etc/sops/age/keys.txt`: the server's private age key.
- `secrets.env`: decrypted from `secrets.sops.env` by `bin/deploy`, next to it. Ignored by Git.

## Users on a server

- `dom`: admin. Needs a password for `sudo`, and isn't in the `docker` group.
- `deploy`: owns `/opt/infra`, is in the `docker` group (so effectively root), runs `bin/deploy`.
- `ci`: used by GitHub Actions. Can only run `bin/deploy`, as `deploy`, through sudoers.

There are no per-service users on the server.

## Rules for stacks

- Set `name:` in every compose file.
- Pin every image version. No `latest`.
- Bind-mount data from absolute `/srv/<stack>/...` paths. No named volumes. Relative paths are only
  for config files in this repo.
- `restart: unless-stopped`, and a healthcheck where the image allows one.
- List `config.env` and then `secrets.env` under `env_file`. For only two or three plain settings,
  use `environment:` instead. Never name a file just `.env`.
- Mount config folders, not single files. Git replaces files, which breaks single-file mounts.
  A change in `config/` recreates the whole stack on the next deploy.
- `bin/deploy` waits 180 seconds for containers to become healthy. A slow stack can set
  `x-deploy: {wait-timeout: <seconds>}` at the top of its compose file.
- The reverse proxy is the service named `revproxy`, one per server at most. It reloads its config
  instead of restarting, and is deployed after every other stack.

### Logs

- Log to stdout where the image allows. Docker keeps and rotates those logs.
- Where an app insists on log files, bind-mount `/srv/<stack>/logs`, rotate them, and add the folder
  to `backup.exclude`.
- `bin/deploy` writes a one-line summary of each run to journald: `journalctl -t deploy`.

### Ports and networks

- Only the public Caddy publishes ports: TCP 80 and 443, and UDP 443.
- Docker bypasses UFW, so servers are set to publish to localhost by default. The public Caddy must
  give addresses explicitly: `0.0.0.0:443:443`, plus `[::]:443:443` for IPv6.
- Public web containers join the external `edge` network with a unique alias. Databases don't.

### Private services

Each has its own Tailscale container, with the app using `network_mode: service:tailscale`:

- Name the services `<service>` and `<service>-tailscale`.
- State in `/srv/<stack>/tailscale`. **Never run two copies from the same state.**
- `TS_AUTH_ONCE: "true"`, `TS_USERSPACE: "false"`, `/dev/net/tun` and `net_admin`.
- `TS_EXTRA_ARGS: --advertise-tags=tag:service`, or the tags it needs.
- Only `TS_AUTHKEY` is secret. The rest goes in the compose file.
- Listen on port 80 wherever possible, so the Tailscale policy needs no extra ports. Use the app's
  own port setting, and check its healthcheck follows. `ports:` doesn't help: Caddy connects to the
  sidecar's Tailscale IP, not the server. If the app's port is fixed, say so in a comment.

### File ownership

- `/srv/<stack>` belongs to root. Folders inside belong to the container's numeric user ID. No
  matching user is needed on the server.
- `bin/deploy` creates missing folders under `/srv/<stack>`, owned by the service's `user:` (root if
  it has none), mode 750. It never changes a folder that exists.
- Every service runs as a fixed, non-root ID, set as `user:` in the compose file and, for own
  images, in the Dockerfile too. IDs start at 10001, are never reused, and are unique across both
  servers. Find the highest with `grep -rn 'user:' hosts/`.
- A third-party image that can't run as any user, or must start as root, keeps its own user. Say
  why in a comment, and if it isn't root, repeat it as a numeric `user:`. Tailscale sidecars run as
  root, because they manage a network interface; no comment needed.

## Secrets

- Edited on Dom's Mac with `sops <file>`. The public age keys are in `.sops.yaml`.
- After changing `.sops.yaml`, run `sops updatekeys` on each affected file.
- Keys starting `age1pq1` are the newer post-quantum type. They're about 2,000 characters long.
- Never decrypt secrets into the conversation, and never print them in scripts or workflows.

## Deploys

- App repos build and push an image, then commit the new tag here. They never touch the servers.
- The deploy workflow joins the tailnet as `tag:github-ci`, then runs over Tailscale SSH:
  `ssh ci@<host> sudo -u deploy /opt/infra/bin/deploy [stack]`
- Tracked files edited on a server are lost on the next deploy. Change them here instead.
- Actions logs are public.
- Pin actions to an exact version, such as `@v7.0.1`, not a major version or a branch. Pin any action
  in a job that can reach the servers, such as the Tailscale one, to a commit SHA with the version as
  a comment. Never use `pull_request_target`.

## Conventions

- Bash: `set -euo pipefail`, and must pass `shellcheck`.
- UK English.
- Ask Dom before running anything that changes a server, DNS or the Tailscale policy.
