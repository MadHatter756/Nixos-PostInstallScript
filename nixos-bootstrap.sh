#!/usr/bin/env bash
#
# nixos-bootstrap.sh
#
# Turns a freshly installed NixOS machine into one of the hosts of the
# multi-device flake kept in a PRIVATE GitHub repository.
#
# What it does, in order:
#   1. Makes sure git, ssh and gh are available (re-runs itself in nix-shell).
#   2. Gets access to the private repository, one of two ways:
#        ssh : creates an SSH key on this machine, shows the public key, and
#              waits while you add it to the repo as a GitHub "Deploy key".
#        gh  : logs in with `gh auth login` (device code in the browser) and
#              clones over HTTPS.
#      No token is ever written into this script.
#   3. Moves the existing /etc/nixos to /etc/nixos.bak-<date>.
#   4. Clones the repository into /etc/nixos.
#   5. Copies this machine's hardware-configuration.nix into ./<Host>/.
#      (Optional) creates a brand new ./<Host>/ folder if the host is new.
#   6. Runs: nixos-rebuild switch --flake /etc/nixos#<Host>
#   7. (Optional) sets a login password for the host's user.
#   8. Hands /etc/nixos to your user: makes them the owner and gives them the
#      GitHub access, so `git pull` / `git push` there work without sudo.
#      (nixos-rebuild itself still needs sudo.)
#
# Usage (as root):
#   sudo bash nixos-bootstrap.sh
#   sudo bash nixos-bootstrap.sh --repo you/nixos-config --host Vespers --auth ssh
#
# Options:
#   --repo   <repo>    owner/name, https://github.com/owner/name(.git) or
#                      git@github.com:owner/name.git   (asked if missing)
#   --host   <Host>    flake host, e.g. Vespers, Allmind, Overseer, Redguns
#                      (asked if missing, with a list of the repo's folders)
#   --auth   ssh|gh    how to reach the private repo   (asked if missing)
#   --branch <branch>  branch to clone (default: the repo's default branch)
#   --boot             use `nixos-rebuild boot` instead of `switch`
#   -h, --help         show this help
#

set -euo pipefail


# ── SETTINGS ─────────────────────────────────────────────────────────────

CONFIG_DIR="/etc/nixos"
BACKUP_DIR="/etc/nixos.bak-$(date +%Y%m%d-%H%M%S)"
SSH_KEY="/root/.ssh/nixos-config_ed25519"
SSH_KNOWN_HOSTS="/root/.ssh/known_hosts_github"

# GitHub's published SSH host key (docs.github.com, "GitHub's SSH key
# fingerprints"). Pinned here so the first connection can't be spoofed.
GITHUB_HOST_KEY="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

# Main user of each known host, used only to offer setting a password.
declare -A HOST_USERS=(
  [Vespers]="rusty"
  [Allmind]="iguazu"
  [Redguns]="michigan"
)

# Flakes are still "experimental" on a fresh install; turn them on for
# every nix command this script runs.
export NIX_CONFIG="experimental-features = nix-command flakes"


# ── SMALL HELPERS ────────────────────────────────────────────────────────

say()  { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ask "Question" "default"  -> prints the answer
ask() {
  local question="$1" default="${2:-}" answer
  if [[ -n "$default" ]]; then
    read -r -p "    $question [$default]: " answer
    echo "${answer:-$default}"
  else
    read -r -p "    $question: " answer
    echo "$answer"
  fi
}

# confirm "Question" "y|n"  -> exit status 0 for yes
confirm() {
  local question="$1" default="${2:-y}" hint answer
  if [[ "$default" == "y" ]]; then hint="Y/n"; else hint="y/N"; fi
  read -r -p "    $question [$hint]: " answer
  answer="${answer:-$default}"
  [[ "$answer" =~ ^[Yy] ]]
}

show_help() {
  # Prints the comment block at the top of this file.
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}


# ── ARGUMENTS ────────────────────────────────────────────────────────────

REPO=""
HOST=""
AUTH=""
BRANCH=""
REBUILD_ACTION="switch"

ORIGINAL_ARGS=("$@")

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)   REPO="${2:-}";   shift 2 ;;
    --host)   HOST="${2:-}";   shift 2 ;;
    --auth)   AUTH="${2:-}";   shift 2 ;;
    --branch) BRANCH="${2:-}"; shift 2 ;;
    --boot)   REBUILD_ACTION="boot"; shift ;;
    -h|--help) show_help; exit 0 ;;
    *) die "Unknown option: $1 (see --help)" ;;
  esac
done


# ── STEP 0: ROOT + TOOLS ─────────────────────────────────────────────────

[[ $EUID -eq 0 ]] || die "Run this as root: sudo bash $0"

# If git/ssh/gh are missing, run this same script again inside a nix-shell
# that has them. BOOTSTRAP_IN_NIX_SHELL stops it from looping.
if [[ -z "${BOOTSTRAP_IN_NIX_SHELL:-}" ]] &&
   ! { command -v git && command -v ssh-keygen && command -v gh; } >/dev/null 2>&1; then
  say "Getting git, openssh and gh through nix-shell (first time may take a minute)"
  rerun="bash $(printf '%q' "$(readlink -f "$0")")"
  for arg in "${ORIGINAL_ARGS[@]}"; do
    rerun+=" $(printf '%q' "$arg")"
  done
  export BOOTSTRAP_IN_NIX_SHELL=1
  exec nix-shell -p git openssh gh --run "$rerun"
fi

for tool in git ssh ssh-keygen gh nixos-rebuild; do
  command -v "$tool" >/dev/null || die "'$tool' is not available."
done


# ── STEP 1: WHICH REPO, WHICH AUTH ───────────────────────────────────────

say "Repository"

if [[ -z "$REPO" ]]; then
  info "Examples: you/nixos-config   or   https://github.com/you/nixos-config"
  REPO="$(ask "GitHub repository holding the flake")"
fi
[[ -n "$REPO" ]] || die "No repository given."

# Reduce any accepted form to "owner/name".
REPO_SLUG="$REPO"
REPO_SLUG="${REPO_SLUG#https://github.com/}"
REPO_SLUG="${REPO_SLUG#http://github.com/}"
REPO_SLUG="${REPO_SLUG#git@github.com:}"
REPO_SLUG="${REPO_SLUG#ssh://git@github.com/}"
REPO_SLUG="${REPO_SLUG%.git}"
REPO_SLUG="${REPO_SLUG%/}"
[[ "$REPO_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
  die "Could not read '$REPO' as a GitHub repository (expected owner/name)."
info "Using github.com/$REPO_SLUG"

if [[ -z "$AUTH" ]]; then
  info "How should this machine get into the private repo?"
  info "  ssh : new SSH key on this machine, added as a Deploy key (recommended)"
  info "  gh  : log in to your GitHub account with a code in the browser"
  AUTH="$(ask "Choose ssh or gh" "ssh")"
fi
[[ "$AUTH" == "ssh" || "$AUTH" == "gh" ]] || die "--auth must be 'ssh' or 'gh'."


# ── STEP 2: AUTHENTICATE ─────────────────────────────────────────────────

setup_ssh_auth() {
  say "SSH deploy key"

  mkdir -p /root/.ssh
  chmod 700 /root/.ssh

  # Trust GitHub's real host key, kept in a file of its own.
  echo "$GITHUB_HOST_KEY" > "$SSH_KNOWN_HOSTS"

  if [[ -f "$SSH_KEY" ]]; then
    info "Reusing existing key $SSH_KEY"
  else
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" \
      -C "nixos-config@$(hostname)-$(date +%Y%m%d)" >/dev/null
    info "Created $SSH_KEY"
  fi

  # Tell git to use exactly this key and host key. Nothing is written to
  # ~/.ssh/config, so a home-manager managed ssh config is never touched.
  export GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o UserKnownHostsFile=$SSH_KNOWN_HOSTS"

  echo
  info "Add this public key to the repository:"
  info "  https://github.com/$REPO_SLUG/settings/keys/new"
  info "  Title: $(hostname)   (tick 'Allow write access' so you can push from here)"
  echo
  echo "    $(cat "$SSH_KEY.pub")"
  echo

  while true; do
    read -r -p "    Press Enter once the key is added (or type q to quit): " reply
    [[ "$reply" == "q" ]] && die "Stopped by user."

    # `ssh -T git@github.com` exits 1 even on success, so check the text.
    ssh_output="$($GIT_SSH_COMMAND -T -o BatchMode=yes git@github.com 2>&1 || true)"
    if [[ "$ssh_output" == *"successfully authenticated"* ]]; then
      info "GitHub accepted the key."
      break
    fi
    warn "GitHub did not accept the key yet. Check that it was saved, then try again."
  done

  CLONE_URL="git@github.com:$REPO_SLUG.git"
}

setup_gh_auth() {
  say "GitHub login (device code)"

  if gh auth status --hostname github.com >/dev/null 2>&1; then
    info "Already logged in to GitHub."
  else
    info "gh will show a one-time code. Open https://github.com/login/device"
    info "on any device (phone is fine), enter the code, and approve."
    gh auth login --hostname github.com --git-protocol https --web
  fi

  # Lets plain `git` (and nix) use the gh login for https://github.com.
  gh auth setup-git --hostname github.com

  CLONE_URL="https://github.com/$REPO_SLUG.git"
}

if [[ "$AUTH" == "ssh" ]]; then
  setup_ssh_auth
else
  setup_gh_auth
fi


# ── STEP 3 + 4: BACK UP /etc/nixos AND CLONE ─────────────────────────────

say "Getting the flake into $CONFIG_DIR"

GENERATED_DIR=""   # where the installer's generated files end up

if [[ -d "$CONFIG_DIR/.git" ]]; then
  # Script was run before: just update the existing clone.
  info "$CONFIG_DIR is already a git clone, pulling instead of cloning."
  git -C "$CONFIG_DIR" pull --ff-only

  # Reuse the installer's files from the newest earlier backup, if any.
  GENERATED_DIR="$(find /etc -maxdepth 1 -type d -name 'nixos.bak-*' | sort | tail -n 1)"
  [[ -n "$GENERATED_DIR" ]] && info "Installer files from earlier backup: $GENERATED_DIR"
else
  if [[ -e "$CONFIG_DIR" ]]; then
    mv "$CONFIG_DIR" "$BACKUP_DIR"
    GENERATED_DIR="$BACKUP_DIR"
    info "Old $CONFIG_DIR moved to $BACKUP_DIR"
  fi

  if [[ -n "$BRANCH" ]]; then
    git clone --branch "$BRANCH" "$CLONE_URL" "$CONFIG_DIR"
  else
    git clone "$CLONE_URL" "$CONFIG_DIR"
  fi
fi

[[ -f "$CONFIG_DIR/flake.nix" ]] || die "No flake.nix at the top of the repository."


# ── STEP 5: PICK THE HOST ────────────────────────────────────────────────

say "Host"

# Host folders = top-level folders that contain a configuration.nix.
mapfile -t KNOWN_HOSTS < <(
  find "$CONFIG_DIR" -mindepth 2 -maxdepth 2 -name configuration.nix -printf '%h\n' |
    xargs -r -n1 basename | sort
)

if [[ -z "$HOST" ]]; then
  info "Hosts in the repo: ${KNOWN_HOSTS[*]:-(none)}"

  # Suggest the host whose name matches this machine's hostname, if any.
  suggestion=""
  for h in "${KNOWN_HOSTS[@]}"; do
    if [[ "${h,,}" == "$(hostname | tr '[:upper:]' '[:lower:]')" ]]; then
      suggestion="$h"
    fi
  done
  HOST="$(ask "Which host is this machine? (a new name creates a new host)" "$suggestion")"
fi
[[ -n "$HOST" ]] || die "No host given."
[[ "$HOST" =~ ^[A-Za-z0-9_-]+$ ]] || die "Host name may only use letters, digits, - and _."

HOST_DIR="$CONFIG_DIR/$HOST"

if [[ "$HOST" == "Overseer" && "$(uname -m)" != "aarch64" ]]; then
  warn "Overseer is the aarch64 uConsole, but this machine is $(uname -m)."
  confirm "Continue anyway?" "n" || die "Stopped."
fi


# ── STEP 5b (optional): SCAFFOLD A NEW HOST ──────────────────────────────

scaffold_new_host() {
  say "Creating new host folder ./$HOST/"

  mkdir -p "$HOST_DIR"

  # Start from the installer's generated configuration.nix, so whatever
  # was chosen at install time (bootloader, locale, users) is kept.
  if [[ -n "$GENERATED_DIR" && -f "$GENERATED_DIR/configuration.nix" ]]; then
    cp "$GENERATED_DIR/configuration.nix" "$HOST_DIR/configuration.nix"
  else
    nixos-generate-config --dir "$HOST_DIR" >/dev/null
    rm -f "$HOST_DIR/hardware-configuration.nix"   # copied in the next step
  fi

  # Small extra module for the settings the flake setup needs.
  cat > "$HOST_DIR/host.nix" <<EOF
# Added by nixos-bootstrap.sh for the new host "$HOST".
{ ... }:
{
  networking.hostName = "$HOST";
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
}
EOF

  # Add ./host.nix right after ./hardware-configuration.nix in imports.
  if grep -q '\./hardware-configuration\.nix' "$HOST_DIR/configuration.nix"; then
    sed -i 's|\(\s*\)\./hardware-configuration\.nix|&\n\1./host.nix|' \
      "$HOST_DIR/configuration.nix"
  else
    warn "Could not find the imports list; add ./host.nix to ./$HOST/configuration.nix by hand."
  fi

  local host_lower="${HOST,,}"
  local snippet="/root/flake-snippet-$HOST.txt"
  cat > "$snippet" <<EOF
# ── Add to inputs ──
    # $HOST
    nixpkgs-$host_lower.url = "github:NixOS/nixpkgs/nixos-26.05";

# ── Add to outputs (next to the other nixosConfigurations) ──
      # $HOST configuration
      nixosConfigurations.$HOST = inputs.nixpkgs-$host_lower.lib.nixosSystem {
        specialArgs = { inherit inputs; };
        modules = [
          ./$HOST/configuration.nix
        ];
      };
EOF

  echo
  info "flake.nix also needs an entry for $HOST. Suggested lines:"
  echo
  sed 's/^/    /' "$snippet"
  echo
  info "(saved to $snippet; home-manager can be added later like the other hosts)"
  if confirm "Open flake.nix in an editor now to add them?" "y"; then
    "${EDITOR:-nano}" "$CONFIG_DIR/flake.nix"
  fi

  grep -q "nixosConfigurations\.$HOST\b" "$CONFIG_DIR/flake.nix" ||
    die "flake.nix still has no nixosConfigurations.$HOST. Add it, then run this script again."
}

if [[ ! -f "$HOST_DIR/configuration.nix" ]]; then
  warn "There is no ./$HOST/configuration.nix in the repo."
  if confirm "Create a new host '$HOST' from this machine's generated config?" "y"; then
    scaffold_new_host
  else
    die "Unknown host '$HOST'. Known hosts: ${KNOWN_HOSTS[*]}"
  fi
fi

grep -q "nixosConfigurations\.$HOST\b" "$CONFIG_DIR/flake.nix" ||
  warn "flake.nix has no line 'nixosConfigurations.$HOST'; the rebuild may fail."


# ── STEP 5c: HARDWARE CONFIGURATION ──────────────────────────────────────

say "hardware-configuration.nix for $HOST"

NEW_HW="$(mktemp)"
if [[ -n "$GENERATED_DIR" && -f "$GENERATED_DIR/hardware-configuration.nix" ]]; then
  cp "$GENERATED_DIR/hardware-configuration.nix" "$NEW_HW"
  info "Using the one the installer generated ($GENERATED_DIR)."
else
  nixos-generate-config --show-hardware-config > "$NEW_HW" 2>/dev/null
  info "Generated a fresh one for this machine."
fi

TARGET_HW="$HOST_DIR/hardware-configuration.nix"
if [[ ! -f "$TARGET_HW" ]]; then
  cp "$NEW_HW" "$TARGET_HW"
  info "Copied to ./$HOST/hardware-configuration.nix"
elif cmp -s "$NEW_HW" "$TARGET_HW"; then
  info "The repo's copy is already identical."
else
  warn "The repo already has a different ./$HOST/hardware-configuration.nix:"
  diff -u "$TARGET_HW" "$NEW_HW" | head -n 40 || true
  if confirm "Replace it with this machine's version? (needed if disks changed)" "y"; then
    cp "$NEW_HW" "$TARGET_HW"
    info "Replaced."
  else
    info "Kept the repo's version."
  fi
fi
rm -f "$NEW_HW"

# A flake inside a git repo only sees files git knows about. -f also covers
# a hardware-configuration.nix listed in .gitignore. Nothing is committed.
git -C "$CONFIG_DIR" add -f "$HOST/"


# ── STEP 6: REBUILD ──────────────────────────────────────────────────────

say "nixos-rebuild $REBUILD_ACTION --flake $CONFIG_DIR#$HOST"
info "The first build downloads a lot; this can take a while."

nixos-rebuild "$REBUILD_ACTION" --flake "$CONFIG_DIR#$HOST"


# ── STEP 7 (optional): PASSWORD FOR THE HOST'S USER ──────────────────────

say "User password"

user_name="${HOST_USERS[$HOST]:-}"
info "A user declared in the flake has no password unless the config sets one."
user_name="$(ask "Set a password for which user? (blank to skip)" "$user_name")"
if [[ -n "$user_name" ]]; then
  if id "$user_name" >/dev/null 2>&1; then
    passwd "$user_name"
  else
    warn "User '$user_name' does not exist on this system (yet)."
  fi
fi


# ── STEP 8: HAND THE REPO TO YOUR USER ───────────────────────────────────

hand_over_repo() {
  local owner="$1"
  local home group
  home="$(getent passwd "$owner" | cut -d: -f6)"
  group="$(id -gn "$owner")"

  # 1. GitHub access for the user, stored in the repo's own .git/config so
  #    it applies to /etc/nixos only and doesn't clash with home-manager.
  if [[ "$AUTH" == "ssh" ]]; then
    install -d -m 700 -o "$owner" -g "$group" "$home/.ssh"
    install -m 600 -o "$owner" -g "$group" "$SSH_KEY"         "$home/.ssh/nixos-config_ed25519"
    install -m 644 -o "$owner" -g "$group" "$SSH_KEY.pub"     "$home/.ssh/nixos-config_ed25519.pub"
    install -m 644 -o "$owner" -g "$group" "$SSH_KNOWN_HOSTS" "$home/.ssh/known_hosts_github"
    git -C "$CONFIG_DIR" config core.sshCommand \
      "ssh -i $home/.ssh/nixos-config_ed25519 -o IdentitiesOnly=yes -o UserKnownHostsFile=$home/.ssh/known_hosts_github"
    info "Deploy key copied to $home/.ssh/nixos-config_ed25519"
    info "Pushing needs 'Allow write access' on the deploy key (editable on GitHub later)."
  else
    if [[ -d /root/.config/gh && ! -e "$home/.config/gh" ]]; then
      install -d -o "$owner" -g "$group" "$home/.config"
      cp -R /root/.config/gh "$home/.config/gh"
      chown -R "$owner:$group" "$home/.config/gh"
      info "GitHub login copied to $home/.config/gh"
    fi
    git -C "$CONFIG_DIR" config --replace-all \
      credential.https://github.com.helper '!gh auth git-credential'
    if [[ ! -x "/etc/profiles/per-user/$owner/bin/gh" && ! -x /run/current-system/sw/bin/gh ]]; then
      warn "gh is not installed in $HOST's config. Add pkgs.gh to it, or pull/push will ask for a password."
    fi
  fi

  # 2. Name and email for your commits (only for this repo).
  local git_name git_email
  git_name="$(ask "Name for git commits (blank to skip)" "")"
  [[ -n "$git_name" ]] && git -C "$CONFIG_DIR" config user.name "$git_name"
  git_email="$(ask "Email for git commits (blank to skip)" "")"
  [[ -n "$git_email" ]] && git -C "$CONFIG_DIR" config user.email "$git_email"

  # 3. Make the user the owner of every file in /etc/nixos.
  chown -R "$owner:$group" "$CONFIG_DIR"
  info "$CONFIG_DIR now belongs to $owner:$group"

  # 4. Root still reads the repo (sudo nixos-rebuild, re-runs of this
  #    script); tell root's git that a repo owned by someone else is fine.
  local safe_dirs
  safe_dirs="$(git config --global --get-all safe.directory 2>/dev/null || true)"
  if ! grep -qxF "$CONFIG_DIR" <<< "$safe_dirs"; then
    git config --global --add safe.directory "$CONFIG_DIR"
  fi
}

say "Hand $CONFIG_DIR to your user"

owner="$(ask "Which user should own $CONFIG_DIR and pull/push? (blank to keep root)" "${user_name:-${HOST_USERS[$HOST]:-}}")"
OWNER=""
if [[ -n "$owner" ]]; then
  if id "$owner" >/dev/null 2>&1; then
    hand_over_repo "$owner"
    OWNER="$owner"
  else
    warn "User '$owner' does not exist; $CONFIG_DIR stays owned by root."
  fi
fi


# ── DONE ─────────────────────────────────────────────────────────────────

say "Done"
info "Flake:   $CONFIG_DIR   (host $HOST)"
[[ -n "$GENERATED_DIR" ]] && info "Backup:  $GENERATED_DIR"
info "Changes not committed yet:"
git -C "$CONFIG_DIR" status --short | sed 's/^/      /'
if [[ -n "$OWNER" ]]; then
  info "As $OWNER, no sudo needed:"
  info "  cd $CONFIG_DIR && git commit -m 'Add $HOST hardware config' && git push"
  info "  cd $CONFIG_DIR && git pull"
else
  info "Commit them when ready:  cd $CONFIG_DIR && sudo git commit -m 'Add $HOST hardware config'"
fi
info "Rebuild after changes:   sudo nixos-rebuild switch --flake $CONFIG_DIR#$HOST"
[[ "$REBUILD_ACTION" == "boot" ]] && info "Reboot to start the new system."
exit 0
