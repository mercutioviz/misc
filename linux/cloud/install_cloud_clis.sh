#!/usr/bin/env bash
# install_cloud_clis.sh
# Idempotent installer/updater for the AWS, Azure, and Google Cloud CLIs.
#
# For each tool it will:
#   1. Make sure the right apt repo is configured (adding it only if missing).
#   2. Check whether the tool is installed and whether a newer version exists.
#   3. Install or upgrade only when needed.
#   4. Print a summary of what actually happened for each cloud.
#
# Safe to re-run. A second run on an up-to-date machine changes nothing.
#
# Everything is installed via apt:
#   azure-cli         -> Microsoft's official apt repo (packages.microsoft.com)
#   google-cloud-cli  -> Google's official apt repo (packages.cloud.google.com)
#   awscli            -> the distro's own package. AWS publishes no apt repo for
#                        CLI v2, so on Debian we prefer <codename>-backports,
#                        which carries a much newer v2 than stable does
#                        (e.g. bookworm: 2.9.19 in stable vs 2.17.3 in backports).
#                        Still behind upstream; see NOTE at the bottom of the file.
#
# Tested on Debian 12 (bookworm), amd64. Should also work on Ubuntu, where the
# backports step is skipped and the distro's own awscli is used instead.
#
# Run as root:  sudo ./install_cloud_clis.sh
#
# Options:
#   -n, --dry-run      Report what would change without installing anything.
#   -c, --check-creds  Only audit credentials; skip installing. Does NOT need
#                      root, and you should run it WITHOUT sudo so it can see
#                      the environment variables in your current shell.
#       --no-creds     Install only; skip the credential audit.
#   -h, --help         Show usage.
#
# CREDENTIAL AUDIT
# After installing, the script reports whether each cloud has credentials, from
# environment variables and from the on-disk config of the invoking user. Secret
# values are redacted to the last 4 characters; non-secret settings (region,
# project, profile) are shown in full. When a cloud has no credentials, it
# prints the commands needed to set them up.
#
# Note: sudo runs with env_reset, which strips AWS_*/AZURE_*/GOOGLE_* variables.
# A sudo'd run therefore cannot see your shell's env vars and will say so; run
# "./install_cloud_clis.sh --check-creds" unprivileged for a full picture.

set -euo pipefail

############################################
# TUNABLES
############################################

KEYRING_DIR="/etc/apt/keyrings"
SOURCES_DIR="/etc/apt/sources.list.d"

AZURE_PKG="azure-cli"
AZURE_REPO_URL="https://packages.microsoft.com/repos/azure-cli/"
AZURE_KEY_URL="https://packages.microsoft.com/keys/microsoft.asc"
AZURE_KEYRING="${KEYRING_DIR}/microsoft.gpg"
AZURE_LIST="${SOURCES_DIR}/azure-cli.list"

GCP_PKG="google-cloud-cli"
GCP_REPO_URL="https://packages.cloud.google.com/apt"
GCP_REPO_SUITE="cloud-sdk"
GCP_KEY_URL="https://packages.cloud.google.com/apt/doc/apt-key.gpg"
GCP_KEYRING="${KEYRING_DIR}/cloud.google.gpg"
GCP_LIST="${SOURCES_DIR}/google-cloud-sdk.list"

AWS_PKG="awscli"
AWS_PREFER_BACKPORTS=1          # Debian only; set to 0 to use plain stable
BACKPORTS_URL="https://deb.debian.org/debian"
BACKPORTS_LIST="${SOURCES_DIR}/backports.list"

DEPS=(ca-certificates curl gnupg apt-transport-https)

# Environment variables worth reporting, per cloud. Anything whose name matches
# SECRET_VAR_RE has its value redacted; everything else is printed in full.
AWS_VARS=(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
          AWS_PROFILE AWS_DEFAULT_PROFILE AWS_REGION AWS_DEFAULT_REGION
          AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE
          AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE)

AZURE_VARS=(AZURE_CLIENT_ID AZURE_CLIENT_SECRET AZURE_TENANT_ID
            AZURE_SUBSCRIPTION_ID AZURE_CLIENT_CERTIFICATE_PATH
            AZURE_USERNAME AZURE_PASSWORD
            ARM_CLIENT_ID ARM_CLIENT_SECRET ARM_TENANT_ID ARM_SUBSCRIPTION_ID)

GCP_VARS=(GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CREDENTIALS
          GOOGLE_CLOUD_PROJECT GCLOUD_PROJECT GCP_PROJECT
          CLOUDSDK_CORE_PROJECT CLOUDSDK_CORE_ACCOUNT CLOUDSDK_CONFIG)

# Vars holding a filesystem path: print in full (the path is the useful part,
# and it is not a secret) plus whether the file actually exists. Checked FIRST,
# so e.g. AWS_WEB_IDENTITY_TOKEN_FILE is treated as a path, not as a token.
PATH_VAR_RE='(_FILE$|_PATH$|^GOOGLE_APPLICATION_CREDENTIALS$|^CLOUDSDK_CONFIG$)'

# Vars holding a secret or a credential half: redact to the last 4 chars.
# ACCESS_KEY_ID is included so env and on-disk keys are redacted consistently.
SECRET_VAR_RE='(SECRET|PASSWORD|TOKEN|_KEY$|ACCESS_KEY_ID$|^GOOGLE_CREDENTIALS$|CLIENT_ID|TENANT_ID|SUBSCRIPTION_ID)'

DRY_RUN=0
CHECK_CREDS_ONLY=0
RUN_CREDS=1

############################################
# ARGUMENT PARSING
############################################

usage() {
  # Print the leading comment block (everything after the shebang up to the
  # first non-comment line), so usage can never drift from the header.
  awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run)     DRY_RUN=1; shift ;;
    -c|--check-creds) CHECK_CREDS_ONLY=1; shift ;;
    --no-creds)       RUN_CREDS=0; shift ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; echo "Try --help" >&2; exit 1 ;;
  esac
done

############################################
# PRE-FLIGHT
############################################

# Root is only needed to install. The credential audit deliberately runs
# unprivileged so it can see the caller's environment variables.
if [[ "$CHECK_CREDS_ONLY" -eq 0 && "${EUID}" -ne 0 ]]; then
  echo "This script must be run as root to install. Use: sudo $0" >&2
  echo "To audit credentials only (no root needed): $0 --check-creds" >&2
  exit 1
fi

if [[ "$CHECK_CREDS_ONLY" -eq 0 ]] && ! command -v apt-get >/dev/null 2>&1; then
  echo "apt-get not found. This script only supports Debian-based distros." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

# shellcheck disable=SC1091
. /etc/os-release
DISTRO_ID="${ID:-unknown}"
CODENAME="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"

if [[ "$CHECK_CREDS_ONLY" -eq 0 && -z "$CODENAME" ]]; then
  echo "Could not determine distro codename from /etc/os-release." >&2
  exit 1
fi

# Per-tool outcome, filled in as we go and printed at the end.
declare -A RESULT=()
APT_DIRTY=1   # 1 = need an `apt-get update` before querying/installing

############################################
# HELPERS
############################################

say()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }

run() {
  # Execute, or just narrate when --dry-run.
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

apt_refresh() {
  # Update package lists at most once per "dirty" marking.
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

ensure_keyring() {
  # Download a signing key to a keyring file if it isn't already there.
  local url="$1" dest="$2" name="$3"
  if [[ -s "$dest" ]]; then
    return 0
  fi
  say "Installing $name signing key -> $dest"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '     [dry-run] fetch %s\n' "$url"
    return 0
  fi
  install -d -m 0755 "$KEYRING_DIR"
  local tmp
  tmp="$(mktemp)"
  if ! curl -fsSL "$url" -o "$tmp"; then
    rm -f "$tmp"
    warn "Failed to download $name key from $url"
    return 1
  fi
  # Keys are served as ASCII armor; dearmor only if that's what we got.
  if grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$tmp"; then
    gpg --dearmor --yes --output "$dest" "$tmp"
  else
    cp "$tmp" "$dest"
  fi
  rm -f "$tmp"
  chmod 0644 "$dest"
}

ensure_source_line() {
  # Write a one-line apt source file. Only called when the repo isn't already
  # usable; an existing file is backed up rather than silently overwritten.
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
    cp -a "$file" "${file}.bak.$(date +%Y%m%d%H%M%S)"
    warn "Existing $file backed up before being replaced."
  fi
  printf '%s\n' "$line" > "$file"
  chmod 0644 "$file"
  APT_DIRTY=1
}

ensure_repo() {
  # Configure a vendor repo ONLY if apt can't already resolve the package.
  # This asks apt directly instead of grepping sources files, so a repo that is
  # already working is left completely alone -- no matter how it was declared
  # (classic .list, deb822 .sources, a mirror list) or where its key lives.
  #   ensure_repo <pkg> <key_url> <keyring> <list_file> <source_line> <name>
  local pkg="$1" key_url="$2" keyring="$3" file="$4" line="$5" name="$6"

  if [[ -n "$(candidate_version "$pkg")" ]]; then
    say "$name: apt repo already configured, leaving it as-is"
    return 0
  fi

  say "$name: no install candidate yet; configuring official apt repo"
  ensure_keyring "$key_url" "$keyring" "$name" || return 1
  ensure_source_line "$file" "$line" "$name"
  apt_refresh
}

sync_package() {
  # The shared install/upgrade/report path. Sets RESULT[$label].
  #   sync_package <label> <pkg> [apt target release]
  local label="$1" pkg="$2" target="${3:-}"
  local cur cand

  cur="$(installed_version "$pkg")"
  cand="$(candidate_version "$pkg" "$target")"

  if [[ -z "$cand" || "$cand" == "(none)" ]]; then
    RESULT["$label"]="ERROR: no install candidate for '$pkg' (repo missing or unreachable)"
    return 1
  fi

  local -a apt_args=(install -y)
  [[ -n "$target" ]] && apt_args+=(-t "$target")
  apt_args+=("$pkg")

  if [[ -z "$cur" ]]; then
    say "$label: not installed; installing $cand"
    if run apt-get "${apt_args[@]}"; then
      if [[ "$DRY_RUN" -eq 1 ]]; then
        RESULT["$label"]="WOULD INSTALL $cand"
      else
        RESULT["$label"]="INSTALLED $cand"
      fi
    else
      RESULT["$label"]="ERROR: install of $pkg failed"
      return 1
    fi
    return 0
  fi

  if [[ "$cur" == "$cand" ]]; then
    RESULT["$label"]="UP-TO-DATE $cur"
    say "$label: already at $cur, nothing to do"
    return 0
  fi

  if dpkg --compare-versions "$cand" gt "$cur"; then
    say "$label: upgrading $cur -> $cand"
    if run apt-get "${apt_args[@]}"; then
      if [[ "$DRY_RUN" -eq 1 ]]; then
        RESULT["$label"]="WOULD UPGRADE $cur -> $cand"
      else
        RESULT["$label"]="UPGRADED $cur -> $cand"
      fi
    else
      RESULT["$label"]="ERROR: upgrade of $pkg failed (still at $cur)"
      return 1
    fi
  else
    # Installed is newer than anything the repos offer. Don't downgrade.
    RESULT["$label"]="UP-TO-DATE $cur (newer than repo candidate $cand; left alone)"
    say "$label: installed $cur is newer than candidate $cand; leaving it alone"
  fi
}

############################################
# DEPENDENCIES
############################################

install_deps() {
  local missing=()
  local p
  for p in "${DEPS[@]}"; do
    [[ -n "$(installed_version "$p")" ]] || missing+=("$p")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    apt_refresh
    say "Installing prerequisites: ${missing[*]}"
    run apt-get install -y "${missing[@]}"
  fi
}

############################################
# AZURE
############################################

do_azure() {
  say "--- Azure CLI ---"
  ensure_repo "$AZURE_PKG" "$AZURE_KEY_URL" "$AZURE_KEYRING" "$AZURE_LIST" \
    "deb [arch=${ARCH} signed-by=${AZURE_KEYRING}] ${AZURE_REPO_URL} ${CODENAME} main" \
    "Azure CLI" || {
      RESULT[Azure]="ERROR: could not configure Microsoft apt repo"
      return 1
    }
  sync_package "Azure" "$AZURE_PKG"
}

############################################
# GOOGLE CLOUD
############################################

do_gcp() {
  say "--- Google Cloud CLI ---"
  ensure_repo "$GCP_PKG" "$GCP_KEY_URL" "$GCP_KEYRING" "$GCP_LIST" \
    "deb [arch=${ARCH} signed-by=${GCP_KEYRING}] ${GCP_REPO_URL} ${GCP_REPO_SUITE} main" \
    "Google Cloud CLI" || {
      RESULT[GCP]="ERROR: could not configure Google Cloud apt repo"
      return 1
    }
  sync_package "GCP" "$GCP_PKG"
}

############################################
# AWS
############################################

backports_available() {
  # True if apt can already see <codename>-backports, however it's declared.
  apt-cache policy 2>/dev/null | grep -q "${CODENAME}-backports"
}

do_aws() {
  say "--- AWS CLI ---"
  local target=""

  if [[ "$AWS_PREFER_BACKPORTS" -eq 1 && "$DISTRO_ID" == "debian" ]]; then
    if ! backports_available; then
      ensure_source_line "$BACKPORTS_LIST" \
        "deb ${BACKPORTS_URL} ${CODENAME}-backports main" \
        "Debian backports"
      apt_refresh
    fi
    if backports_available; then
      # Only target backports if it actually carries awscli.
      if [[ -n "$(candidate_version "$AWS_PKG" "${CODENAME}-backports")" ]]; then
        target="${CODENAME}-backports"
        say "AWS: using ${target} (newer awscli than ${CODENAME} stable)"
      else
        warn "No awscli in ${CODENAME}-backports; falling back to stable."
      fi
    else
      warn "Could not enable ${CODENAME}-backports; falling back to stable."
    fi
  elif [[ "$DISTRO_ID" != "debian" ]]; then
    say "AWS: ${DISTRO_ID} detected; using the distro's own awscli package"
  fi

  apt_refresh
  sync_package "AWS" "$AWS_PKG" "$target"
}

############################################
# CREDENTIAL AUDIT
############################################

# Resolve the invoking user and their home, NOT root's. Under sudo, $HOME is
# /root, so ~/.aws would be the wrong directory entirely.
CRED_USER="${SUDO_USER:-${USER:-$(id -un)}}"
CRED_HOME="$(getent passwd "$CRED_USER" 2>/dev/null | cut -d: -f6)"
[[ -n "$CRED_HOME" ]] || CRED_HOME="${HOME:-/home/$CRED_USER}"

# sudo's env_reset wipes cloud vars, so a privileged run can't see the caller's
# shell environment. Track that so we report "unknown" instead of "none found".
ENV_VISIBLE=1
[[ -n "${SUDO_USER:-}" ]] && ENV_VISIBLE=0

CREDS_FOUND=0   # set by each cloud's check; drives the help text

redact() {
  # Show only the tail of a secret, plus its length, never the whole value.
  local v="$1" n=${#1}
  if (( n <= 4 )); then
    printf '**** (%d chars)' "$n"
  else
    printf '****%s (%d chars)' "${v: -4}" "$n"
  fi
}

show_var() {
  # Print one env var: paths in full (flagged if missing), secrets redacted,
  # everything else verbatim.
  local name="$1" val="${!1:-}"
  [[ -n "$val" ]] || return 1
  if [[ "$name" =~ $PATH_VAR_RE ]]; then
    if [[ -e "$val" ]]; then
      printf '       %-34s %s\n' "$name" "$val"
    else
      printf '       %-34s %s\n' "$name" "$val  [!] does not exist"
    fi
  elif [[ "$name" =~ $SECRET_VAR_RE ]]; then
    printf '       %-34s %s\n' "$name" "$(redact "$val")"
  else
    printf '       %-34s %s\n' "$name" "$val"
  fi
  return 0
}

check_env_vars() {
  # Report any set vars from the given list. Returns 0 if at least one was set.
  local -n _vars="$1"
  local found=0 v
  for v in "${_vars[@]}"; do
    show_var "$v" && found=1
  done
  return $(( found ? 0 : 1 ))
}

env_note() {
  if [[ "$ENV_VISIBLE" -eq 0 ]]; then
    printf '       (not checked: sudo stripped the environment -- re-run as\n'
    printf '        "%s --check-creds" without sudo to scan it)\n' "$0"
  else
    printf '       none set\n'
  fi
}

file_note() {
  # Print path with mode+mtime so the user can see how old/exposed it is.
  local f="$1"
  if [[ -r "$f" ]]; then
    printf '       %-34s %s\n' "$(basename "$f")" \
      "$(stat -c 'mode %a, modified %y' "$f" 2>/dev/null | cut -d. -f1)"
  fi
}

# ---------- AWS ----------
creds_aws() {
  local found=0 cred_file cfg_file profiles
  cred_file="${AWS_SHARED_CREDENTIALS_FILE:-$CRED_HOME/.aws/credentials}"
  cfg_file="${AWS_CONFIG_FILE:-$CRED_HOME/.aws/config}"

  echo "  AWS"
  echo "    environment variables:"
  if check_env_vars AWS_VARS; then found=1; else env_note; fi

  echo "    config files (user: $CRED_USER):"
  if [[ -r "$cred_file" || -r "$cfg_file" ]]; then
    file_note "$cred_file"
    file_note "$cfg_file"
    # Profile names are not secrets; the keys inside them are.
    if [[ -r "$cred_file" ]]; then
      profiles="$(grep -oE '^\[[^]]+\]' "$cred_file" 2>/dev/null | tr -d '[]' | paste -sd', ' -)"
      [[ -n "$profiles" ]] && printf '       %-34s %s\n' "profiles" "$profiles" && found=1
      # Show that a key exists and its tail, without ever printing the secret.
      local k
      k="$(grep -oE '^[[:space:]]*aws_access_key_id[[:space:]]*=.*' "$cred_file" 2>/dev/null \
            | head -1 | sed -E 's/.*=[[:space:]]*//')"
      [[ -n "$k" ]] && printf '       %-34s %s\n' "aws_access_key_id" "$(redact "$k")"
      grep -qE '^[[:space:]]*aws_secret_access_key' "$cred_file" 2>/dev/null \
        && printf '       %-34s %s\n' "aws_secret_access_key" "present (redacted)"
    fi
    if [[ -r "$cfg_file" ]]; then
      local region
      region="$(grep -oE '^[[:space:]]*region[[:space:]]*=.*' "$cfg_file" 2>/dev/null \
                 | head -1 | sed -E 's/.*=[[:space:]]*//')"
      [[ -n "$region" ]] && printf '       %-34s %s\n' "region" "$region"
      grep -q 'sso_start_url' "$cfg_file" 2>/dev/null \
        && printf '       %-34s %s\n' "sso" "SSO profile configured" && found=1
    fi
  else
    echo "       none found"
  fi

  if [[ "$found" -eq 1 ]]; then
    echo "    => credentials present"
  else
    cat <<'EOF'
    => NO credentials found. To configure:
         aws configure                 # static access key + region
         aws configure sso             # AWS IAM Identity Center (SSO)
       or export for this shell only:
         export AWS_ACCESS_KEY_ID=...  AWS_SECRET_ACCESS_KEY=...
         export AWS_DEFAULT_REGION=us-east-1
       Verify with: aws sts get-caller-identity
EOF
  fi
  return $(( found ? 0 : 1 ))
}

# ---------- AZURE ----------
creds_azure() {
  local found=0 profile sp_file azdir
  azdir="${AZURE_CONFIG_DIR:-$CRED_HOME/.azure}"
  profile="$azdir/azureProfile.json"
  sp_file="$azdir/service_principal_entries.json"

  echo "  Azure"
  echo "    environment variables:"
  if check_env_vars AZURE_VARS; then found=1; else env_note; fi

  echo "    config files (user: $CRED_USER):"
  if [[ -d "$azdir" ]]; then
    file_note "$profile"
    # A logged-out profile still exists but carries only an installationId,
    # so presence of the file proves nothing -- look for real subscriptions.
    if [[ -r "$profile" ]] && grep -q '"subscriptions"[[:space:]]*:[[:space:]]*\[[[:space:]]*{' "$profile" 2>/dev/null; then
      local names
      names="$(grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]+"' "$profile" 2>/dev/null \
                | sed -E 's/.*:[[:space:]]*"//; s/"$//' | head -5 | paste -sd', ' -)"
      [[ -n "$names" ]] && printf '       %-34s %s\n' "subscriptions" "$names"
      found=1
    else
      printf '       %-34s %s\n' "login state" "no subscriptions in profile (logged out)"
    fi
    if [[ -r "$sp_file" ]]; then
      printf '       %-34s %s\n' "service principals" "stored (redacted)"
      found=1
    fi
  else
    echo "       none found"
  fi

  if [[ "$found" -eq 1 ]]; then
    echo "    => credentials present"
  else
    cat <<'EOF'
    => NO credentials found. To configure:
         az login                      # interactive browser / device code
         az login --use-device-code    # for headless or SSH sessions
       or for a service principal:
         az login --service-principal -u <app-id> -p <secret> --tenant <tenant>
       Verify with: az account show
EOF
  fi
  return $(( found ? 0 : 1 ))
}

# ---------- GCP ----------
creds_gcp() {
  local found=0 gdir active cfg adc
  gdir="${CLOUDSDK_CONFIG:-$CRED_HOME/.config/gcloud}"
  adc="$gdir/application_default_credentials.json"

  echo "  GCP"
  echo "    environment variables:"
  if check_env_vars GCP_VARS; then found=1; else env_note; fi

  echo "    config files (user: $CRED_USER):"
  if [[ -d "$gdir" ]]; then
    # credentials.db exists (and is ~12KB) even with zero accounts, so its
    # presence is not evidence. The active config's account line is.
    active="$(cat "$gdir/active_config" 2>/dev/null || echo default)"
    cfg="$gdir/configurations/config_$active"
    printf '       %-34s %s\n' "active config" "$active"
    if [[ -r "$cfg" ]]; then
      local acct proj
      acct="$(grep -oE '^[[:space:]]*account[[:space:]]*=.*' "$cfg" 2>/dev/null | head -1 | sed -E 's/.*=[[:space:]]*//')"
      proj="$(grep -oE '^[[:space:]]*project[[:space:]]*=.*' "$cfg" 2>/dev/null | head -1 | sed -E 's/.*=[[:space:]]*//')"
      if [[ -n "$acct" ]]; then
        printf '       %-34s %s\n' "account" "$acct"
        found=1
      fi
      [[ -n "$proj" ]] && printf '       %-34s %s\n' "project" "$proj"
    fi
    if [[ -r "$adc" ]]; then
      printf '       %-34s %s\n' "application default creds" "present (redacted)"
      found=1
    fi
    [[ "$found" -eq 0 ]] && printf '       %-34s %s\n' "credentials.db" "no credentialed accounts"
  else
    echo "       none found"
  fi

  if [[ "$found" -eq 1 ]]; then
    echo "    => credentials present"
  else
    cat <<'EOF'
    => NO credentials found. To configure:
         gcloud auth login                       # user account
         gcloud auth application-default login   # for SDKs/Terraform (ADC)
         gcloud config set project <project-id>
       or for a service account key file:
         gcloud auth activate-service-account --key-file=key.json
         export GOOGLE_APPLICATION_CREDENTIALS=/path/to/key.json
       Verify with: gcloud auth list
EOF
  fi
  return $(( found ? 0 : 1 ))
}

audit_credentials() {
  echo
  echo "============== CREDENTIALS =============="
  if [[ "$ENV_VISIBLE" -eq 0 ]]; then
    warn "Running under sudo: shell environment variables are not visible."
  fi
  creds_aws   || true
  echo
  creds_azure || true
  echo
  creds_gcp   || true
  echo "========================================="
}

############################################
# MAIN
############################################

say "Detected: ${PRETTY_NAME:-$DISTRO_ID} (${CODENAME}, ${ARCH})"

# Credential-audit-only mode: no root, no apt, no changes.
if [[ "$CHECK_CREDS_ONLY" -eq 1 ]]; then
  audit_credentials
  exit 0
fi

[[ "$DRY_RUN" -eq 1 ]] && say "DRY RUN - no changes will be made"

install_deps
apt_refresh

# Each cloud is independent: one failing must not stop the others.
do_azure || true
do_gcp   || true
do_aws   || true

############################################
# REPORT
############################################

echo
echo "================ SUMMARY ================"
failed=0
for tool in AWS Azure GCP; do
  status="${RESULT[$tool]:-ERROR: not processed}"
  printf '%-6s %s\n' "$tool" "$status"
  [[ "$status" == ERROR:* ]] && failed=1
done
echo "========================================="

if [[ "$DRY_RUN" -eq 0 ]]; then
  echo
  echo "Versions now on PATH:"
  for c in aws az gcloud; do
    if command -v "$c" >/dev/null 2>&1; then
      case "$c" in
        aws)    printf '  %-7s %s\n' "$c" "$(aws --version 2>&1)" ;;
        az)     printf '  %-7s %s\n' "$c" "$(az version --output tsv 2>/dev/null | head -1 | cut -f1)" ;;
        gcloud) printf '  %-7s %s\n' "$c" "$(gcloud --version 2>/dev/null | head -1)" ;;
      esac
    else
      printf '  %-7s not on PATH\n' "$c"
    fi
  done
fi

if [[ "$RUN_CREDS" -eq 1 ]]; then
  audit_credentials
fi

exit "$failed"

# NOTE on AWS CLI versions
# ------------------------
# AWS does not publish an apt repo for CLI v2; the only always-current option is
# their zip installer, which drops a self-contained copy in /usr/local/bin and
# would shadow the apt-managed /usr/bin/aws. This script deliberately stays in
# apt, so the AWS CLI here will trail upstream. If you ever need a very recent
# AWS CLI for a new service or flag, install it out-of-band from
# https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip and be aware you will
# then have two aws binaries to keep straight.
