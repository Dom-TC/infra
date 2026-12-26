# Infra

This repo contains all the scripts and definitions for services that run on my personal servers.  Servers belonging to DCS or SID are not included here.

On a update to this repo, each server will pull any changes, and run the deploy script to restart services as needed.  This repo is expected to live at `/opt/infra` on any given server.  Service data is expected at `/srv/<service name>`

## How to

### Setup a new server

1. Spin up a new server on Linode / Digital Ocean etc.
