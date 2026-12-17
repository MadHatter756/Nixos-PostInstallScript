# nixos-bootstrap.sh

Sets up a freshly installed NixOS machine from your private flake repo.

## Run it

1. Install NixOS normally, reboot, log in, connect to the network.
2. Download and run the script:

   ```sh
   curl -LO https://raw.githubusercontent.com/MadHatter756/Nixos-PostInstallScript/main/nixos-bootstrap.sh
   sudo bash nixos-bootstrap.sh
   ```

   (`curl` is on a default NixOS install. Without it:
   `nix-shell -p curl --run "curl -LO <url above>"`.)

   It asks for anything missing. Or pass everything up front:

   ```sh
   sudo bash nixos-bootstrap.sh --repo you/nixos-config --host Vespers --auth ssh
   ```

## Getting into the private repo

- `--auth ssh` (default, recommended): the script creates
  `/root/.ssh/nixos-config_ed25519`, prints the public key and a link to
  `https://github.com/<you>/<repo>/settings/keys/new`. Paste it there as a
  Deploy key, tick "Allow write access" (needed to push), press Enter, and it
  checks that GitHub accepts it.
  GitHub's host key is pinned in the script, so the first connection is verified.
- `--auth gh`: runs `gh auth login` with a one-time code you approve at
  github.com/login/device (phone works), then clones over HTTPS. This logs root
  in to your whole GitHub account, so the deploy key is the narrower option.

No token is stored in the script.

## What it changes

- Moves the old `/etc/nixos` to `/etc/nixos.bak-<date>` and clones the repo into `/etc/nixos`.
- Copies the installer's `hardware-configuration.nix` into `./<Host>/`. If the
  repo already has a different one, it shows the diff and asks before replacing.
- Runs `git add` on `./<Host>/` (the flake only sees files git knows about).
  Nothing is committed or pushed.
- Runs `nixos-rebuild switch --flake /etc/nixos#<Host>` (`--boot` to use `boot` instead).
- Offers to set a password for the host's user (rusty, iguazu, michigan), since
  users created by the flake have none unless the config sets one.
- Hands `/etc/nixos` to that user, so you never need sudo for git there:
  - makes them the owner of every file in it,
  - copies the deploy key to `~/.ssh/nixos-config_ed25519` (or the `gh` login
    to `~/.config/gh`) and points the repo's own `.git/config` at it, so
    nothing in a home-manager managed `~/.ssh/config` or git config is touched,
  - asks for a name and email for commits (saved for this repo only),
  - tells root's git that the user-owned repo is fine, so `sudo nixos-rebuild` still works.

## Day to day, after bootstrapping

```sh
cd /etc/nixos
git pull                                  # no sudo
git commit -am "Change something" && git push
sudo nixos-rebuild switch --flake /etc/nixos#Vespers   # only this needs sudo
```

With `--auth gh`, add `pkgs.gh` to the host's config so git can use the login.

## New host

Give a host name that has no folder yet, for example `--host Lancer`. The script:

- creates `./Lancer/configuration.nix` from the installer's generated one,
- adds `./Lancer/host.nix` (hostname + flakes on) to its imports,
- prints the `nixpkgs-lancer` input and `nixosConfigurations.Lancer` lines to
  add to `flake.nix`, and offers to open it in nano.

If `flake.nix` still has no entry, it stops; run it again after adding it.

## Running it again

It is safe to re-run. If `/etc/nixos` is already a clone it pulls instead of
cloning, reuses the existing SSH key, and takes the installer's files from the
newest `/etc/nixos.bak-*`.
