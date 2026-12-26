# Infra

This repo contains all the scripts and definitions for services that run on my personal servers. Servers belonging to DCS or SID are not included here.

On a update to this repo, each server will pull any changes, and run the deploy script to restart services as needed. This repo is expected to live at `/opt/infra` on any given server. Service data is expected at `/srv/<service name>`

## How to

### Setup a new server

1. If an old server is using the name `<host>` in Tailscale, rename or remove it first.
2. Create a new [auth-key in TailScale](https://console.tailscale.com/admin/settings/keys)
   - One time only
   - Not ephemeral
   - Tagged to `server`
3. Create a provider level firewall (ufw is configered but this is still advised.)

   | Server                  | Inbound                  |
   | ----------------------- | ------------------------ |
   | internal                | Nothing                  |
   | public                  | TCP 80, TCP 443, UDP 443 |
   | Both, during setup only | TCP 22 from your own IP  |

   Set the default **outbound** policy to Accept. With Drop, the server has no DNS or internet access.

4. Create the server with Ubuntu 26.X LTS, your SSH key and the firewall attached.
5. Run the bootstrap script

```bash
scp bin/bootstrap.sh root@<public-ip>:
ssh -t root@<public-ip> bash bootstrap.sh <host> dom
```

The script asks for a password for `dom` (remember to save it in 1Password) and the Tailscale auth key, created in 2.
It finishes by printing the server's **age public key**, which you need in step 10.
Once the repo is cloned, it deletes the copy you uploaded: use `/opt/infra/bin/bootstrap.sh` from then on.

6. Confirm you can ssh into the server via tailscale with `ssh dom@<host>`.
7. Confirm you can access sudo with `sudo -v`.
8. Reboot the server
9. Lockdown the server firewall `sudo bash /opt/infra/bin/bootstrap.sh lockdown`

At this point you can only access the server via tailscale, and not SSH over the internet.

10. Add the outputted public key to the `hosts/<host>/` rule in `.sops.yaml`, then re-encrypt its secrets.

```bash
find hosts/<host> -name '*.sops.env' -exec sops updatekeys -y {} \;
git add .sops.yaml hosts/<host>
git commit -m "Add <host> age key"
git push
```

If this server **replaces** an old one, add `[skip ci]` to the commit message and follow
"Replacing a server" before going further.

### Manually trigger a deployment

Deploys are triggered automatically on a push to the GitHub repo. To run it by hand, on the server:

```bash
sudo -u deploy /opt/infra/bin/deploy
sudo docker ps
```

### Turn on backups

Create a B2 bucket and key, and `hosts/<host>/backup.sops.env` (see `bin/backup.sh` for what goes
in it). Once that's pushed, on the server:

```bash
sudo /opt/infra/bin/backup.sh install
sudo systemctl start infra-backup
sudo /opt/infra/bin/backup.sh restic snapshots
```

