#!/usr/bin/env bash
# setup_new_host.sh
# Customize a freshly deployed Debian, Ubuntu or Kali instance.
#
# Does everything that normally gets done by hand on a new box:
#
#   1.  apt update + full upgrade (non-interactive, keeps existing conffiles)
#   2.  Debian backports, then a second upgrade pass against it
#   3.  Base packages: tmux git net-tools dnsutils tshark termshark htop curl
#       ca-certificates gnupg jq sqlite3 zsh python3+venv+pip and friends
#   4.  The misc repo cloned to ~/misc (over HTTPS, then the remote is
#       switched back to SSH so your pushes keep working)
#   5.  Docker CE from Docker's own apt repo, with the compose v2 plugin
#   6.  zsh + oh-my-zsh + the zsh-autosuggestions / zsh-syntax-highlighting
#       plugins, and zsh made the login shell
#   7.  Dotfiles from this repo: ~/.tmux.conf (inner by default), ~/.zshrc,
#       custom aliases, git identity
#   8.  A 4GB swap file, via linux/scripts/create_swap.sh
#   9.  Non-root packet capture for tshark/termshark
#   10. Terraform and Tailscale apt repos + packages
#   11. AWS/Azure/GCP CLIs, via linux/cloud/install_cloud_clis.sh
#
# Safe to re-run. Anything already done is detected and left alone. Every
# dotfile it replaces is backed up to <file>.bak.<timestamp> first.
#
# Tested on Debian 12 (bookworm), amd64. Written to also handle Debian 13,
# Ubuntu, and Kali rolling -- see the DISTRO NOTES at the bottom of the file.
#
# Run as root:  sudo ./setup_new_host.sh
#
# The per-user half of the work (oh-my-zsh, dotfiles, the repo clone, group
# membership, login shell) is applied to $SUDO_USER, not to root. Use --user
# when there is no SUDO_USER, such as from cloud-init.
#
# Options:
#   -n, --dry-run        Report what would change without changing anything.
#   -u, --user NAME      User to configure (default: $SUDO_USER).
#   -r, --repo-dir PATH  Where the misc repo lives / should be cloned to
#                        (default: this script's own checkout, else ~/misc).
#   -t, --tmux-role ROLE "inner" (default) or "outer". Picks which of the two
#                        tmux configs becomes ~/.tmux.conf. Use "outer" when
#                        building a new bastion / jump host.
#       --force-docker-ce  Replace an existing distro docker.io install with
#                        Docker CE. Without this, docker.io is left alone.
#   -h, --help           Show this help.
#
# Skip flags (everything runs by default):
#   --no-upgrade  --no-backports  --no-packages  --no-repo  --no-docker
#   --no-omz      --no-dotfiles   --no-swap      --no-capture-perms
#   --no-hashicorp  --no-tailscale  --no-cloud
#
# Examples:
#   sudo ./setup_new_host.sh                      # the works
#   sudo ./setup_new_host.sh -n                   # see what it would do
#   sudo ./setup_new_host.sh --tmux-role outer    # new bastion
#   sudo ./setup_new_host.sh --no-cloud --no-tailscale --no-hashicorp
#
# WHAT THIS DOES TO THE SECURITY POSTURE OF THE BOX
# Adding the user to the "docker" group is equivalent to giving them root.
# Adding them to the "wireshark" group gives them packet capture on every
# interface. Both are deliberate and both are needed for the lab workflow
# these boxes exist for, but on a shared host they are two paths to privilege
# for anyone who gets a shell. Use --no-docker / --no-capture-perms if that is
# not what you want.

set -euo pipefail

############################################
# TUNABLES
############################################

REPO_HTTPS_URL="https://github.com/mercutioviz/misc.git"
REPO_SSH_URL="git@github.com:mercutioviz/misc.git"

GIT_USER_NAME="Michael S Collins"
GIT_USER_EMAIL="mscollins@barracuda.com"

ZSH_PATH="/usr/bin/zsh"
OMZ_INSTALL_URL="https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh"

# External oh-my-zsh plugins, cloned into $ZSH_CUSTOM/plugins.
# "git", "docker" and "tmux" are built in and need no download.
OMZ_PLUGIN_REPOS=(
  "zsh-autosuggestions|https://github.com/zsh-users/zsh-autosuggestions.git"
  "zsh-syntax-highlighting|https://github.com/zsh-users/zsh-syntax-highlighting.git"
)

KEYRING_DIR="/etc/apt/keyrings"
SHARED_KEYRING_DIR="/usr/share/keyrings"
SOURCES_DIR="/etc/apt/sources.list.d"

BACKPORTS_URL="https://deb.debian.org/debian"
BACKPORTS_LIST="${SOURCES_DIR}/backports.list"

DOCKER_PKGS=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
DOCKER_FALLBACK_PKGS=(docker.io docker-compose)
DOCKER_KEYRING="${KEYRING_DIR}/docker.gpg"
DOCKER_LIST="${SOURCES_DIR}/docker.list"

HASHICORP_PKG="terraform"
HASHICORP_KEY_URL="https://apt.releases.hashicorp.com/gpg"
HASHICORP_REPO_URL="https://apt.releases.hashicorp.com"
HASHICORP_KEYRING="${SHARED_KEYRING_DIR}/hashicorp-archive-keyring.gpg"
HASHICORP_LIST="${SOURCES_DIR}/hashicorp.list"

TAILSCALE_PKG="tailscale"
TAILSCALE_KEYRING="${SHARED_KEYRING_DIR}/tailscale-archive-keyring.gpg"
TAILSCALE_LIST="${SOURCES_DIR}/tailscale.list"

# Kali rolling is a Debian derivative, but none of the third-party vendors
# above publish a "kali-rolling" suite. Point them at this Debian release
# instead. Bump it when Kali's base moves on.
KALI_VENDOR_DISTRO="debian"
KALI_VENDOR_CODENAME="bookworm"

# The swap file create_swap.sh manages. Only used here to report what we did.
SWAPFILE="/swapfile"

# Base package set. Anything the running distro does not carry is reported and
# skipped rather than failing the whole install.
BASE_PKGS=(
  tmux git
  net-tools dnsutils
  tshark termshark
  htop
  curl wget ca-certificates gnupg apt-transport-https
  jq sqlite3
  python3 python3-venv python3-pip
  zsh
  vim nano tree unzip ripgrep fzf
  build-essential
  libcap2-bin
)

# apt options that keep an unattended run from stopping on a conffile prompt.
APT_OPTS=(-y -o "Dpkg::Options::=--force-confdef" -o "Dpkg::Options::=--force-confold")

############################################
# OPTIONS
############################################

DRY_RUN=0
OPT_USER=""
OPT_REPO_DIR=""
TMUX_ROLE="inner"
FORCE_DOCKER_CE=0

DO_UPGRADE=1
DO_BACKPORTS=1
DO_PACKAGES=1
DO_REPO=1
DO_DOCKER=1
DO_OMZ=1
DO_DOTFILES=1
DO_SWAP=1
DO_CAPTURE_PERMS=1
DO_HASHICORP=1
DO_TAILSCALE=1
DO_CLOUD=1

usage() {
  # Print the leading comment block (everything after the shebang up to the
  # first non-comment line), so usage can never drift from the header.
  awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run)         DRY_RUN=1; shift ;;
    -u|--user)            OPT_USER="${2:-}"; shift 2 ;;
    -r|--repo-dir)        OPT_REPO_DIR="${2:-}"; shift 2 ;;
    -t|--tmux-role)       TMUX_ROLE="${2:-}"; shift 2 ;;
    --force-docker-ce)    FORCE_DOCKER_CE=1; shift ;;
    --no-upgrade)         DO_UPGRADE=0; shift ;;
    --no-backports)       DO_BACKPORTS=0; shift ;;
    --no-packages)        DO_PACKAGES=0; shift ;;
    --no-repo)            DO_REPO=0; shift ;;
    --no-docker)          DO_DOCKER=0; shift ;;
    --no-omz)             DO_OMZ=0; shift ;;
    --no-dotfiles)        DO_DOTFILES=0; shift ;;
    --no-swap)            DO_SWAP=0; shift ;;
    --no-capture-perms)   DO_CAPTURE_PERMS=0; shift ;;
    --no-hashicorp)       DO_HASHICORP=0; shift ;;
    --no-tailscale)       DO_TAILSCALE=0; shift ;;
    --no-cloud)           DO_CLOUD=0; shift ;;
    -h|--help)            usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; echo "Try --help" >&2; exit 1 ;;
  esac
done

if [[ "$TMUX_ROLE" != "inner" && "$TMUX_ROLE" != "outer" ]]; then
  echo "--tmux-role must be 'inner' or 'outer', got: '$TMUX_ROLE'" >&2
  exit 1
fi

############################################
# OUTPUT HELPERS
############################################

say()  { printf '==> %s\n' "$*"; }
step() { printf '    %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
hr()   { printf '\n######## %s ########\n' "$*"; }

run() {
  # Execute, or just narrate when --dry-run.
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

verb() {
  # verb <dry-run wording> <real wording>
  # Keeps the summary honest: a dry run must never claim it INSTALLED
  # something. Mirrors the WOULD INSTALL / INSTALLED split that
  # install_cloud_clis.sh already uses.
  if [[ "$DRY_RUN" -eq 1 ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}

############################################
# PRE-FLIGHT
############################################

if [[ "${EUID}" -ne 0 ]]; then
  echo "This script must be run as root. Use: sudo $0" >&2
  exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
  echo "apt-get not found. This script only supports Debian-based distros." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

# shellcheck disable=SC1091
. /etc/os-release
DISTRO_ID="${ID:-unknown}"
DISTRO_LIKE="${ID_LIKE:-}"
CODENAME="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"

if [[ "$DISTRO_ID" != "debian" && "$DISTRO_ID" != "ubuntu" && "$DISTRO_ID" != "kali" ]]; then
  if [[ "$DISTRO_LIKE" != *debian* ]]; then
    echo "Unsupported distro '$DISTRO_ID'. Debian, Ubuntu and Kali only." >&2
    exit 1
  fi
  warn "Unrecognized distro '$DISTRO_ID' but it claims ID_LIKE=$DISTRO_LIKE; continuing."
fi

if [[ -z "$CODENAME" ]]; then
  echo "Could not determine distro codename from /etc/os-release." >&2
  exit 1
fi

# Which distro/codename to hand to third-party vendor repos. The same as ours,
# except on Kali, where no vendor publishes a matching suite.
VENDOR_DISTRO="$DISTRO_ID"
VENDOR_CODENAME="$CODENAME"
if [[ "$DISTRO_ID" == "kali" ]]; then
  VENDOR_DISTRO="$KALI_VENDOR_DISTRO"
  VENDOR_CODENAME="$KALI_VENDOR_CODENAME"
fi

# Vendor URLs, derived once the distro is known.
DOCKER_KEY_URL="https://download.docker.com/linux/${VENDOR_DISTRO}/gpg"
DOCKER_REPO_URL="https://download.docker.com/linux/${VENDOR_DISTRO}"
TAILSCALE_KEY_URL="https://pkgs.tailscale.com/stable/${VENDOR_DISTRO}/${VENDOR_CODENAME}.noarmor.gpg"
TAILSCALE_REPO_URL="https://pkgs.tailscale.com/stable/${VENDOR_DISTRO}"

# ---- target user -------------------------------------------------------
TARGET_USER="${OPT_USER:-${SUDO_USER:-}}"
if [[ -z "$TARGET_USER" ]]; then
  echo "Cannot tell which user to configure: no --user given and SUDO_USER is unset." >&2
  echo "Re-run as: sudo $0            (from that user's shell)" >&2
  echo "       or: $0 --user <name>   (e.g. from cloud-init)" >&2
  exit 1
fi

if ! getent passwd "$TARGET_USER" >/dev/null 2>&1; then
  echo "User '$TARGET_USER' does not exist on this system." >&2
  exit 1
fi

TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
TARGET_SHELL="$(getent passwd "$TARGET_USER" | cut -d: -f7)"

if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
  echo "Home directory for '$TARGET_USER' is missing or unset: '$TARGET_HOME'" >&2
  exit 1
fi

if [[ "$TARGET_USER" == "root" ]]; then
  warn "Configuring root's own environment. That is unusual; --user <name> is normally what you want."
fi

# ---- repo location -----------------------------------------------------
# Prefer the checkout this script is running from, so running it out of an
# existing clone (or a copied directory on an offline box) needs no network.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CANDIDATE_REPO="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd || true)"

if [[ -n "$OPT_REPO_DIR" ]]; then
  REPO_DIR="$OPT_REPO_DIR"
elif [[ -n "$CANDIDATE_REPO" && -r "$CANDIDATE_REPO/linux/tmux/.tmux.conf.inner" ]]; then
  REPO_DIR="$CANDIDATE_REPO"
else
  REPO_DIR="$TARGET_HOME/misc"
fi

TS="$(date +%Y%m%d%H%M%S)"   # one backup timestamp for the whole run

declare -A RESULT=()
PHASES=()                    # ordered labels, for the summary
NOTES=()                     # follow-up actions to print at the end

record() {
  # record <label> <status text>
  local label="$1"; shift
  RESULT["$label"]="$*"
  local p
  for p in "${PHASES[@]}"; do
    [[ "$p" == "$label" ]] && return 0
  done
  PHASES+=("$label")
}

append_result() {
  # append_result <label> <text>  -- extend a status line already recorded
  local label="$1"; shift
  RESULT["$label"]="${RESULT[$label]:-} $*"
}

note() { NOTES+=("$*"); }

APT_DIRTY=1   # 1 = an apt-get update is needed before querying/installing

############################################
# APT HELPERS
############################################

apt_refresh() {
  if [[ "$APT_DIRTY" -eq 1 ]]; then
    say "Refreshing apt package lists..."
    apt-get update -qq
    APT_DIRTY=0
  fi
}

installed_version() {
  # Echo installed version, or empty string if not installed.
  local pkg="$1" v
  v="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
  # dpkg keeps config-only remnants of removed packages; treat those as absent.
  if [[ -n "$v" ]]; then
    local st
    st="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
    [[ "$st" == *"install ok installed"* ]] || v=""
  fi
  printf '%s' "$v"
}

ver_or_unknown() {
  local v; v="$(installed_version "$1")"
  printf '%s' "${v:-version unknown}"
}

candidate_version() {
  # Echo the version apt would install. Optional 2nd arg = target release.
  local pkg="$1" target="${2:-}" out
  if [[ -n "$target" ]]; then
    out="$(apt-cache -t "$target" policy "$pkg" 2>/dev/null || true)"
  else
    out="$(apt-cache policy "$pkg" 2>/dev/null || true)"
  fi
  printf '%s' "$(awk '/Candidate:/ {print $2; exit}' <<<"$out")"
}

pkg_available() {
  local c; c="$(candidate_version "$1")"
  [[ -n "$c" && "$c" != "(none)" ]]
}

ensure_keyring() {
  # Download a signing key to a keyring file if it isn't already there.
  local url="$1" dest="$2" name="$3"
  [[ -s "$dest" ]] && return 0
  say "Installing $name signing key -> $dest"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] fetch %s\n' "$url"
    return 0
  fi
  install -d -m 0755 "$(dirname "$dest")"
  local tmp
  tmp="$(mktemp)"
  if ! curl -fsSL "$url" -o "$tmp"; then
    rm -f "$tmp"
    warn "Failed to download $name key from $url"
    return 1
  fi
  # Keys come either ASCII-armored or already binary; dearmor only if needed.
  if grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$tmp"; then
    gpg --dearmor --yes --output "$dest" "$tmp"
  else
    cp "$tmp" "$dest"
  fi
  rm -f "$tmp"
  chmod 0644 "$dest"
}

ensure_source_line() {
  # Write a one-line apt source file. An existing file is backed up, never
  # silently clobbered.
  local file="$1" line="$2" name="$3"
  if [[ -f "$file" ]] && grep -qF "$line" "$file"; then
    return 0
  fi
  say "Adding $name apt repo -> $file"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] write: %s\n' "$line"
    return 0
  fi
  if [[ -f "$file" ]]; then
    cp -a "$file" "${file}.bak.${TS}"
    warn "Existing $file backed up before being replaced."
  fi
  printf '%s\n' "$line" > "$file"
  chmod 0644 "$file"
  APT_DIRTY=1
}

ensure_repo() {
  # Configure a vendor repo ONLY if apt can't already resolve the package.
  # Asking apt directly means a repo that already works is left completely
  # alone, no matter how it was declared (.list, deb822 .sources, a mirror).
  #   ensure_repo <pkg> <key_url> <keyring> <list_file> <source_line> <name>
  local pkg="$1" key_url="$2" keyring="$3" file="$4" line="$5" name="$6"

  if pkg_available "$pkg"; then
    step "$name: apt repo already configured, leaving it as-is"
    return 0
  fi

  say "$name: no install candidate yet; configuring official apt repo"
  ensure_keyring "$key_url" "$keyring" "$name" || return 1
  ensure_source_line "$file" "$line" "$name"
  apt_refresh
}

apt_install() {
  run apt-get install "${APT_OPTS[@]}" "$@"
}

############################################
# USER HELPERS
############################################

as_user() {
  # Run a command as the target user, with their HOME, not root's.
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] (as %s) %s\n' "$TARGET_USER" "$*"
    return 0
  fi
  runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" "$@"
}

as_user_read() {
  # Same, but always really runs -- for read-only checks that must work
  # during a dry run too.
  runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" "$@"
}

backup_file() {
  # Copy <file> to <file>.bak.<timestamp>, preserving ownership and mode.
  local f="$1"
  [[ -e "$f" ]] || return 0
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] back up %s -> %s.bak.%s\n' "$f" "$f" "$TS"
    return 0
  fi
  cp -a "$f" "${f}.bak.${TS}"
  step "backed up $(basename "$f") -> $(basename "$f").bak.${TS}"
}

install_user_file() {
  # install_user_file <src> <dest> [mode]
  # Copies src to dest owned by the target user, backing up any existing dest
  # first. A dest that already matches src byte-for-byte is left untouched, so
  # re-runs do not pile up identical backups.
  local src="$1" dest="$2" mode="${3:-0644}"

  if [[ ! -r "$src" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '     [dry-run] would install %s -> %s (source not cloned yet)\n' "$src" "$dest"
      return 0
    fi
    warn "Source file missing, cannot install: $src"
    return 1
  fi

  if [[ -e "$dest" ]] && cmp -s "$src" "$dest"; then
    step "$(basename "$dest") already matches the repo copy"
    return 0
  fi

  backup_file "$dest"
  run install -o "$TARGET_USER" -g "$TARGET_GROUP" -m "$mode" "$src" "$dest"
  [[ "$DRY_RUN" -eq 0 ]] && step "installed $dest"
  return 0
}

in_group() {
  # in_group <user> <group>
  id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx "$2"
}

############################################
# PHASE: APT UPGRADE
############################################

do_upgrade() {
  hr "apt update + upgrade"
  apt_refresh
  say "Running a full upgrade (this is usually the slowest step)..."
  if run apt-get "${APT_OPTS[@]}" dist-upgrade; then
    record Upgrade "$(verb 'WOULD UPGRADE' 'DONE')"
  else
    record Upgrade "ERROR: dist-upgrade failed"
    return 1
  fi
}

############################################
# PHASE: BACKPORTS
############################################

backports_available() {
  apt-cache policy 2>/dev/null | grep -q "${CODENAME}-backports"
}

do_backports() {
  hr "backports"

  if [[ "$DISTRO_ID" != "debian" ]]; then
    record Backports "SKIPPED (${DISTRO_ID} has no ${CODENAME}-backports)"
    step "${DISTRO_ID} does not use Debian backports; nothing to do"
    return 0
  fi

  if backports_available; then
    step "${CODENAME}-backports already enabled"
  else
    ensure_source_line "$BACKPORTS_LIST" \
      "deb ${BACKPORTS_URL} ${CODENAME}-backports main" \
      "Debian backports"
    apt_refresh
    if ! backports_available && [[ "$DRY_RUN" -eq 0 ]]; then
      record Backports "ERROR: could not enable ${CODENAME}-backports"
      return 1
    fi
  fi

  say "Upgrading against ${CODENAME}-backports..."
  if run apt-get "${APT_OPTS[@]}" -t "${CODENAME}-backports" upgrade; then
    record Backports "$(verb 'WOULD UPGRADE against' 'ENABLED + upgraded against') ${CODENAME}-backports"
  else
    record Backports "ENABLED ${CODENAME}-backports (upgrade pass failed)"
    return 1
  fi
}

############################################
# PHASE: BASE PACKAGES
############################################

preseed_wireshark() {
  # Answer the "should non-superusers be able to capture packets?" debconf
  # question BEFORE tshark pulls in wireshark-common, so the install never
  # stops to ask. Idempotent, and called again before dpkg-reconfigure.
  local answer="false"
  [[ "$DO_CAPTURE_PERMS" -eq 1 ]] && answer="true"
  step "preseeding wireshark-common/install-setuid = $answer"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] debconf-set-selections <<< "...install-setuid boolean %s"\n' "$answer"
    return 0
  fi
  echo "wireshark-common wireshark-common/install-setuid boolean $answer" | debconf-set-selections
}

do_packages() {
  hr "base packages"
  apt_refresh
  preseed_wireshark

  local want=() have=() gone=()
  local p
  for p in "${BASE_PKGS[@]}"; do
    if [[ -n "$(installed_version "$p")" ]]; then
      have+=("$p")
    elif pkg_available "$p"; then
      want+=("$p")
    else
      gone+=("$p")
    fi
  done

  [[ ${#have[@]} -gt 0 ]] && step "already installed (${#have[@]}): ${have[*]}"
  [[ ${#gone[@]} -gt 0 ]] && warn "Not available on ${DISTRO_ID} ${CODENAME}, skipping: ${gone[*]}"

  local rc=0
  if [[ ${#want[@]} -eq 0 ]]; then
    record Packages "UP-TO-DATE (all ${#have[@]} present)"
  elif apt_install "${want[@]}"; then
    record Packages "$(verb 'WOULD INSTALL' 'INSTALLED') ${#want[@]}: ${want[*]}"
  else
    record Packages "ERROR: install failed for: ${want[*]}"
    rc=1
  fi

  [[ ${#gone[@]} -gt 0 ]] && append_result Packages "| UNAVAILABLE: ${gone[*]}"

  # Debian 12+ marks the system Python as externally managed (PEP 668), so a
  # bare "pip3 install" outside a venv refuses to run. That is correct
  # behaviour, not a problem to fix; just make sure the idiom is on record.
  if compgen -G "/usr/lib/python3*/EXTERNALLY-MANAGED" >/dev/null 2>&1; then
    note "Python: system pip is PEP 668 externally-managed. Use a venv: python3 -m venv .venv && . .venv/bin/activate"
  fi

  return "$rc"
}

############################################
# PHASE: REPO CLONE
############################################

do_repo() {
  hr "misc repo"

  if [[ -d "$REPO_DIR/.git" ]]; then
    record Repo "PRESENT $REPO_DIR (left as-is)"
    step "using existing checkout at $REPO_DIR"
    return 0
  fi

  if [[ -d "$REPO_DIR" ]]; then
    record Repo "ERROR: $REPO_DIR exists but is not a git checkout"
    return 1
  fi

  if ! command -v git >/dev/null 2>&1 && [[ "$DRY_RUN" -eq 0 ]]; then
    record Repo "ERROR: git is not installed (did --no-packages skip it?)"
    return 1
  fi

  # Clone over HTTPS: a brand-new box has no GitHub SSH key yet. Then point
  # the remote back at SSH so pushes work the way they do everywhere else.
  say "Cloning $REPO_HTTPS_URL -> $REPO_DIR"
  if ! as_user git clone --quiet "$REPO_HTTPS_URL" "$REPO_DIR"; then
    record Repo "ERROR: clone failed (network? repo private?)"
    return 1
  fi
  as_user git -C "$REPO_DIR" remote set-url origin "$REPO_SSH_URL"
  step "remote origin set back to $REPO_SSH_URL"
  record Repo "$(verb 'WOULD CLONE ->' 'CLONED ->') $REPO_DIR"
  note "Repo: origin is SSH. Add this host's key to GitHub before your first push."
}

############################################
# PHASE: DOCKER
############################################

do_docker() {
  hr "docker"

  local existing_dockerio
  existing_dockerio="$(installed_version docker.io)"

  if [[ -n "$existing_dockerio" && "$FORCE_DOCKER_CE" -eq 0 ]]; then
    record Docker "SKIPPED: distro docker.io ${existing_dockerio} present; --force-docker-ce to replace with Docker CE"
    warn "docker.io ${existing_dockerio} found. Not replacing it automatically: that would stop any running containers."
    docker_post_install
    return 0
  fi

  ensure_repo "docker-ce" "$DOCKER_KEY_URL" "$DOCKER_KEYRING" "$DOCKER_LIST" \
    "deb [arch=${ARCH} signed-by=${DOCKER_KEYRING}] ${DOCKER_REPO_URL} ${VENDOR_CODENAME} stable" \
    "Docker CE" || true

  if pkg_available "docker-ce"; then
    if [[ -n "$existing_dockerio" ]]; then
      say "Removing distro docker.io ${existing_dockerio} in favour of Docker CE (--force-docker-ce)"
      run apt-get remove -y docker.io docker-compose containerd runc || true
    fi
    say "Installing Docker CE + compose v2 plugin"
    if apt_install "${DOCKER_PKGS[@]}"; then
      record Docker "$(verb 'WOULD INSTALL docker-ce' "INSTALLED docker-ce $(ver_or_unknown docker-ce)")"
    else
      record Docker "ERROR: docker-ce install failed"
      return 1
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    # The repo was only narrated, not actually added, so apt cannot see
    # docker-ce yet. Do not let that look like the Kali fallback case.
    step "[dry-run] would install: ${DOCKER_PKGS[*]}"
    record Docker "WOULD INSTALL docker-ce + compose v2"
  else
    # Kali rolling, or a codename Docker has not published yet.
    warn "No docker-ce candidate for ${VENDOR_DISTRO}/${VENDOR_CODENAME}; falling back to the distro packages."
    if apt_install "${DOCKER_FALLBACK_PKGS[@]}"; then
      record Docker "FALLBACK: distro docker.io + docker-compose v1"
      note "Docker: fell back to docker.io. compose v1 is EOL -- use 'docker-compose', not 'docker compose', on this host."
    else
      record Docker "ERROR: neither docker-ce nor docker.io could be installed"
      return 1
    fi
  fi

  docker_post_install
}

docker_post_install() {
  # Service + group membership, shared by every path above.
  if command -v systemctl >/dev/null 2>&1; then
    run systemctl enable --now docker || warn "Could not enable the docker service."
  fi

  if getent group docker >/dev/null 2>&1; then
    if in_group "$TARGET_USER" docker; then
      step "$TARGET_USER is already in the docker group"
    else
      run usermod -aG docker "$TARGET_USER"
      step "added $TARGET_USER to the docker group"
      note "Docker: log out and back in for '$TARGET_USER' to pick up the docker group."
    fi
  fi
}

############################################
# PHASE: ZSH + OH MY ZSH
############################################

do_omz() {
  hr "zsh + oh-my-zsh"

  if [[ ! -x "$ZSH_PATH" ]]; then
    record OhMyZsh "ERROR: $ZSH_PATH not found (did --no-packages skip zsh?)"
    return 1
  fi

  # ---- login shell ----
  if [[ "$TARGET_SHELL" == "$ZSH_PATH" ]]; then
    step "login shell is already $ZSH_PATH"
  else
    run chsh -s "$ZSH_PATH" "$TARGET_USER"
    step "login shell for $TARGET_USER set to $ZSH_PATH (was $TARGET_SHELL)"
    note "Shell: log out and back in for zsh to become '$TARGET_USER's login shell."
  fi

  # ---- oh-my-zsh itself ----
  local omz_dir="$TARGET_HOME/.oh-my-zsh"
  if [[ -d "$omz_dir" ]]; then
    step "oh-my-zsh already installed at $omz_dir"
    record OhMyZsh "PRESENT"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] (as %s) fetch and run %s with RUNZSH=no CHSH=no KEEP_ZSHRC=yes\n' \
      "$TARGET_USER" "$OMZ_INSTALL_URL"
    record OhMyZsh "WOULD INSTALL"
  else
    say "Installing oh-my-zsh for $TARGET_USER"
    # KEEP_ZSHRC=yes: the dotfiles phase installs our own .zshrc from the
    # repo, so the installer must not write one of its own. RUNZSH/CHSH off
    # keep it non-interactive.
    local omz_tmp
    omz_tmp="$(mktemp)"
    chmod 0644 "$omz_tmp"
    if ! curl -fsSL "$OMZ_INSTALL_URL" -o "$omz_tmp"; then
      rm -f "$omz_tmp"
      record OhMyZsh "ERROR: could not download the oh-my-zsh installer"
      return 1
    fi
    if as_user env RUNZSH=no CHSH=no KEEP_ZSHRC=yes sh "$omz_tmp"; then
      record OhMyZsh "INSTALLED"
    else
      rm -f "$omz_tmp"
      record OhMyZsh "ERROR: the oh-my-zsh installer failed"
      return 1
    fi
    rm -f "$omz_tmp"
  fi

  # ---- external plugins ----
  local custom_plugins="$omz_dir/custom/plugins"
  run install -d -o "$TARGET_USER" -g "$TARGET_GROUP" -m 0755 "$custom_plugins"

  local entry name url added=0
  for entry in "${OMZ_PLUGIN_REPOS[@]}"; do
    name="${entry%%|*}"
    url="${entry##*|}"
    if [[ -d "$custom_plugins/$name" ]]; then
      step "plugin $name already present"
    elif as_user git clone --quiet --depth 1 "$url" "$custom_plugins/$name"; then
      step "cloned plugin $name"
      added=$(( added + 1 ))
    else
      warn "Failed to clone oh-my-zsh plugin: $name"
    fi
  done

  [[ "$added" -gt 0 ]] && append_result OhMyZsh "+ ${added} plugin(s)"
  return 0
}

############################################
# PHASE: DOTFILES
############################################

do_dotfiles() {
  hr "dotfiles"

  if [[ ! -d "$REPO_DIR" && "$DRY_RUN" -eq 0 ]]; then
    record Dotfiles "ERROR: repo not available at $REPO_DIR"
    return 1
  fi

  local failed=0

  # ---- tmux ----
  say "Installing the ${TMUX_ROLE} tmux config as ~/.tmux.conf"
  install_user_file "$REPO_DIR/linux/tmux/.tmux.conf.${TMUX_ROLE}" \
    "$TARGET_HOME/.tmux.conf" 0644 || failed=1

  # ---- zshrc ----
  # The template carries an @@REPO_DIR@@ placeholder so winclip can be sourced
  # from wherever the repo actually landed.
  local zshrc_src="$REPO_DIR/linux/zsh/zshrc"
  if [[ -r "$zshrc_src" ]]; then
    local rendered
    rendered="$(mktemp)"
    sed "s|@@REPO_DIR@@|${REPO_DIR}|g" "$zshrc_src" > "$rendered"
    install_user_file "$rendered" "$TARGET_HOME/.zshrc" 0644 || failed=1
    rm -f "$rendered"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    step "[dry-run] would render $zshrc_src -> $TARGET_HOME/.zshrc"
  else
    warn "Missing $zshrc_src; leaving ~/.zshrc alone."
    failed=1
  fi

  # ---- custom aliases ----
  # A symlink, not a copy, so editing the repo updates the aliases with no
  # re-run of this script.
  local alias_src="$REPO_DIR/linux/zsh/mc-aliases.zsh"
  local alias_dest="$TARGET_HOME/.oh-my-zsh/custom/mc-aliases.zsh"
  if [[ -d "$TARGET_HOME/.oh-my-zsh/custom" ]]; then
    if [[ -L "$alias_dest" && "$(readlink -f "$alias_dest" 2>/dev/null)" == "$(readlink -f "$alias_src" 2>/dev/null)" ]]; then
      step "mc-aliases.zsh symlink already correct"
    else
      [[ -e "$alias_dest" && ! -L "$alias_dest" ]] && backup_file "$alias_dest"
      run ln -sfn "$alias_src" "$alias_dest"
      run chown -h "$TARGET_USER:$TARGET_GROUP" "$alias_dest"
      [[ "$DRY_RUN" -eq 0 ]] && step "linked mc-aliases.zsh -> $alias_src"
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    step "[dry-run] would link $alias_src -> $alias_dest"
  else
    warn "No \$ZSH_CUSTOM directory; skipping mc-aliases.zsh."
  fi

  # ---- git identity ----
  local cur_name
  cur_name="$(as_user_read git config --global --get user.name 2>/dev/null || true)"
  if [[ "$cur_name" == "$GIT_USER_NAME" ]]; then
    step "git identity is already $GIT_USER_NAME"
  else
    [[ -e "$TARGET_HOME/.gitconfig" ]] && backup_file "$TARGET_HOME/.gitconfig"
    as_user git config --global user.name "$GIT_USER_NAME"
    as_user git config --global user.email "$GIT_USER_EMAIL"
    [[ "$DRY_RUN" -eq 0 ]] && step "git identity set to $GIT_USER_NAME <$GIT_USER_EMAIL>"
  fi

  if [[ "$failed" -eq 0 ]]; then
    record Dotfiles "$(verb 'WOULD INSTALL' 'DONE') (tmux=${TMUX_ROLE})"
  else
    record Dotfiles "PARTIAL: some files could not be installed (see warnings)"
    return 1
  fi
}

############################################
# PHASE: SWAP
############################################

swap_active() {
  # /proc/swaps always stat()s as zero bytes, so test the content, not -s.
  awk 'NR>1 {found=1} END {exit !found}' /proc/swaps 2>/dev/null
}

do_swap() {
  hr "swap"

  # create_swap.sh deliberately exits 1 when swap already exists. That guard
  # is worth keeping, so detect the "already done" case here rather than let
  # its non-zero exit look like a failure.
  if swap_active; then
    local total
    total="$(awk 'NR>1 {sum += $3} END {printf "%.0f", sum/1024}' /proc/swaps)"
    record Swap "UP-TO-DATE (${total}MB already active)"
    step "swap is already on; leaving it alone"
    return 0
  fi

  local script="$REPO_DIR/linux/scripts/create_swap.sh"
  if [[ ! -r "$script" ]]; then
    record Swap "SKIPPED: $script not found"
    return 0
  fi

  say "Creating swap via create_swap.sh"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] bash %s\n' "$script"
    record Swap "WOULD CREATE ${SWAPFILE}"
    return 0
  fi

  if bash "$script"; then
    record Swap "CREATED ${SWAPFILE}"
  else
    record Swap "ERROR: create_swap.sh failed (see its output above)"
    return 1
  fi
}

############################################
# PHASE: PACKET CAPTURE PERMISSIONS
############################################

do_capture_perms() {
  hr "capture permissions"

  if [[ -z "$(installed_version wireshark-common)" && "$DRY_RUN" -eq 0 ]]; then
    record Capture "SKIPPED: wireshark-common is not installed"
    return 0
  fi

  # Re-assert the debconf answer, then apply it to the already-unpacked
  # package: that is what actually sets the dumpcap permissions.
  preseed_wireshark
  run dpkg-reconfigure -f noninteractive wireshark-common || \
    warn "dpkg-reconfigure wireshark-common failed; setting capabilities directly instead."

  if [[ -x /usr/bin/dumpcap ]]; then
    run setcap cap_net_raw,cap_net_admin+eip /usr/bin/dumpcap || \
      warn "setcap on dumpcap failed; capture will need root."
  fi

  if getent group wireshark >/dev/null 2>&1; then
    if in_group "$TARGET_USER" wireshark; then
      step "$TARGET_USER is already in the wireshark group"
      record Capture "UP-TO-DATE"
    else
      run usermod -aG wireshark "$TARGET_USER"
      [[ "$DRY_RUN" -eq 0 ]] && step "added $TARGET_USER to the wireshark group"
      record Capture "$(verb 'WOULD ENABLE' 'ENABLED') for $TARGET_USER"
      note "Capture: log out and back in for '$TARGET_USER' to pick up the wireshark group."
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    record Capture "WOULD ENABLE for $TARGET_USER"
  else
    record Capture "PARTIAL: no wireshark group on this system"
  fi
}

############################################
# PHASE: TERRAFORM
############################################

do_hashicorp() {
  hr "terraform"

  ensure_repo "$HASHICORP_PKG" "$HASHICORP_KEY_URL" "$HASHICORP_KEYRING" \
    "$HASHICORP_LIST" \
    "deb [arch=${ARCH} signed-by=${HASHICORP_KEYRING}] ${HASHICORP_REPO_URL} ${VENDOR_CODENAME} main" \
    "HashiCorp" || {
      record Terraform "ERROR: could not configure the HashiCorp apt repo"
      return 1
    }

  local cur; cur="$(installed_version "$HASHICORP_PKG")"
  [[ -n "$cur" ]] && step "terraform $cur already installed"

  if apt_install "$HASHICORP_PKG"; then
    record Terraform "$(verb 'WOULD INSTALL/UPGRADE terraform' "OK $(ver_or_unknown "$HASHICORP_PKG")")"
  else
    record Terraform "ERROR: terraform install failed"
    return 1
  fi
}

############################################
# PHASE: TAILSCALE
############################################

do_tailscale() {
  hr "tailscale"

  ensure_repo "$TAILSCALE_PKG" "$TAILSCALE_KEY_URL" "$TAILSCALE_KEYRING" \
    "$TAILSCALE_LIST" \
    "deb [signed-by=${TAILSCALE_KEYRING}] ${TAILSCALE_REPO_URL} ${VENDOR_CODENAME} main" \
    "Tailscale" || {
      record Tailscale "ERROR: could not configure the Tailscale apt repo"
      return 1
    }

  if apt_install "$TAILSCALE_PKG"; then
    record Tailscale "$(verb 'WOULD INSTALL tailscale' "INSTALLED $(ver_or_unknown "$TAILSCALE_PKG")") (not authenticated)"
  else
    record Tailscale "ERROR: tailscale install failed"
    return 1
  fi

  if command -v systemctl >/dev/null 2>&1; then
    run systemctl enable --now tailscaled || warn "Could not enable tailscaled."
  fi

  # Installing Tailscale does not join it to your tailnet; that needs an
  # interactive or key-based login, which has no place in an unattended run.
  note "Tailscale: installed but NOT connected. Run: sudo tailscale up"
}

############################################
# PHASE: CLOUD CLIS
############################################

do_cloud() {
  hr "cloud CLIs"

  local script="$REPO_DIR/linux/cloud/install_cloud_clis.sh"
  if [[ ! -r "$script" ]]; then
    record Cloud "SKIPPED: $script not found"
    return 0
  fi

  # --no-creds: the credential audit is noisy in the middle of a build, and
  # under sudo it cannot see the caller's environment variables anyway.
  local args=(--no-creds)
  [[ "$DRY_RUN" -eq 1 ]] && args+=(--dry-run)

  say "Delegating to install_cloud_clis.sh ${args[*]}"
  if bash "$script" "${args[@]}"; then
    record Cloud "DONE (see its own summary above)"
  else
    record Cloud "PARTIAL: one or more clouds reported an error above"
  fi

  note "Cloud: audit credentials unprivileged with: $script --check-creds"
  return 0
}

############################################
# MAIN
############################################

run_phase() {
  # run_phase <enabled 0|1> <label> <function> <skip reason>
  # Phases are independent: a vendor repo being down must not cost you the
  # rest of the build, so a failure is recorded and the run continues.
  local enabled="$1" label="$2" fn="$3" skip="$4"
  if [[ "$enabled" -ne 1 ]]; then
    record "$label" "SKIPPED ($skip)"
    return 0
  fi
  "$fn" || true
}

say "Detected:         ${PRETTY_NAME:-$DISTRO_ID} (${CODENAME}, ${ARCH})"
say "Configuring user: ${TARGET_USER} (home ${TARGET_HOME})"
say "Repo directory:   ${REPO_DIR}"
say "tmux role:        ${TMUX_ROLE}"
if [[ "$DISTRO_ID" == "kali" ]]; then
  say "Kali detected:    vendor repos pointed at ${VENDOR_DISTRO}/${VENDOR_CODENAME}"
fi
[[ "$DRY_RUN" -eq 1 ]] && say "DRY RUN - no changes will be made"

run_phase "$DO_UPGRADE"        Upgrade   do_upgrade       "--no-upgrade"
run_phase "$DO_BACKPORTS"      Backports do_backports     "--no-backports"
run_phase "$DO_PACKAGES"       Packages  do_packages      "--no-packages"
run_phase "$DO_REPO"           Repo      do_repo          "--no-repo"
run_phase "$DO_DOCKER"         Docker    do_docker        "--no-docker"
run_phase "$DO_OMZ"            OhMyZsh   do_omz           "--no-omz"
run_phase "$DO_DOTFILES"       Dotfiles  do_dotfiles      "--no-dotfiles"
run_phase "$DO_SWAP"           Swap      do_swap          "--no-swap"
run_phase "$DO_CAPTURE_PERMS"  Capture   do_capture_perms "--no-capture-perms"
run_phase "$DO_HASHICORP"      Terraform do_hashicorp     "--no-hashicorp"
run_phase "$DO_TAILSCALE"      Tailscale do_tailscale     "--no-tailscale"
run_phase "$DO_CLOUD"          Cloud     do_cloud         "--no-cloud"

############################################
# REPORT
############################################

echo
echo "====================== SUMMARY ======================"
failed=0
for phase in "${PHASES[@]}"; do
  status="${RESULT[$phase]:-not processed}"
  printf '%-10s %s\n' "$phase" "$status"
  [[ "$status" == ERROR:* ]] && failed=1
done
echo "====================================================="

if [[ "$DRY_RUN" -eq 0 ]]; then
  echo
  echo "Versions now on PATH:"
  for c in tmux git docker jq python3 zsh tshark termshark terraform tailscale; do
    if ! command -v "$c" >/dev/null 2>&1; then
      printf '  %-10s not on PATH\n' "$c"
      continue
    fi
    case "$c" in
      tmux)      printf '  %-10s %s\n' "$c" "$(tmux -V 2>&1 | head -1)" ;;
      docker)    printf '  %-10s %s\n' "$c" "$(docker --version 2>&1 | head -1)" ;;
      terraform) printf '  %-10s %s\n' "$c" "$(terraform version 2>/dev/null | head -1)" ;;
      tailscale) printf '  %-10s %s\n' "$c" "$(tailscale version 2>/dev/null | head -1)" ;;
      *)         printf '  %-10s %s\n' "$c" "$("$c" --version 2>&1 | head -1)" ;;
    esac
  done
  if docker compose version >/dev/null 2>&1; then
    printf '  %-10s %s\n' "compose" "$(docker compose version 2>&1 | head -1)"
  elif command -v docker-compose >/dev/null 2>&1; then
    printf '  %-10s %s\n' "compose" "$(docker-compose --version 2>&1 | head -1) (v1, EOL)"
  fi
fi

if [[ ${#NOTES[@]} -gt 0 ]]; then
  echo
  echo "===================== NEXT STEPS ===================="
  for n in "${NOTES[@]}"; do
    printf '  * %s\n' "$n"
  done
  [[ "$DRY_RUN" -eq 0 ]] && printf '  * Backups from this run are suffixed .bak.%s\n' "$TS"
  echo "====================================================="
fi

exit "$failed"

# DISTRO NOTES
# ------------
# Debian 12/13   The reference target. Gets <codename>-backports plus a second
#                upgrade pass against it, and Docker CE from
#                download.docker.com.
#
# Ubuntu         Backports are enabled out of the box, so that phase is
#                skipped. Docker CE and Tailscale both publish Ubuntu suites,
#                so the vendor codename is used unchanged. The default user is
#                usually "ubuntu" rather than "azureuser"; $SUDO_USER covers
#                that automatically.
#
# Kali rolling   Kali has no backports suite, and none of the third-party
#                vendors here publish a "kali-rolling" release. The backports
#                phase is skipped and every vendor repo is pointed at
#                KALI_VENDOR_CODENAME (Debian bookworm) instead. Kali also
#                ships zsh already configured with its own prompt; oh-my-zsh
#                will take that over, and the old ~/.zshrc is backed up --
#                use --no-omz to keep Kali's. Kali already carries most of the
#                base package set, so that phase mostly reports "already
#                installed".
#
# WHAT THIS SCRIPT DELIBERATELY DOES NOT DO
# -----------------------------------------
#  * Authenticate anything. Tailscale, GitHub SSH and all three cloud CLIs end
#    up installed but logged out. Joining a tailnet or a cloud account from an
#    unattended provisioning script is a good way to bake a credential into an
#    image, so those stay manual; the NEXT STEPS block lists them.
#  * Deploy the vulnerable lab apps. linux/scripts/firing_range.sh does that,
#    on purpose and on demand. This script only installs the Docker it needs.
#  * Copy tmux-windows-bastion.sh. That script's hardcoded target list is the
#    point of it, and it belongs on your bastion, not on every new box.
