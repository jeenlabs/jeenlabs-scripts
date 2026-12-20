#!/usr/bin/env bash
# Interactive GitHub laptop setup:
#   - restore Ubuntu apt sources if needed
#   - install git, gh, curl
#   - set Git name from the GitHub profile, and Git email from user input
#   - create or reuse an SSH key
#   - log in to GitHub CLI
#   - upload the SSH key
#   - optionally enable SSH commit signing
#
# Usage:
#   bash setup-github.sh

set -euo pipefail

SSH_DIR="${HOME}/.ssh"
SSH_KEY="${SSH_DIR}/id_ed25519"
SSH_PUB="${SSH_KEY}.pub"
SSH_CONFIG="${SSH_DIR}/config"
ALLOWED_SIGNERS="${SSH_DIR}/allowed_signers"
GITHUB_HOST="github.com"

say()  { printf '\n%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die()  { printf '\nError: %s\n' "$*" >&2; exit 1; }

need_tty() {
  if [[ ! -t 0 ]]; then
    die "Run this script in a terminal so it can ask for input."
  fi
}

ask() {
  local prompt="$1"
  local default="${2-}"
  local reply=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " reply || true
    printf '%s' "${reply:-$default}"
  else
    while [[ -z "$reply" ]]; do
      read -r -p "${prompt}: " reply || true
      if [[ -z "$reply" ]]; then
        printf '  Please enter a value.\n' >&2
      fi
    done
    printf '%s' "$reply"
  fi
}

ask_secret() {
  local prompt="$1"
  local reply=""
  read -r -s -p "${prompt}: " reply || true
  printf '\n' >&2
  printf '%s' "$reply"
}

ask_yn() {
  local prompt="$1"
  local default="${2:-n}"
  local hint="y/N"
  local reply=""
  [[ "$default" == "y" ]] && hint="Y/n"
  while true; do
    read -r -p "${prompt} [${hint}]: " reply || true
    reply="${reply:-$default}"
    case "${reply,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *) printf '  Please answer y or n.\n' ;;
    esac
  done
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

ubuntu_codename() {
  # shellcheck disable=SC1091
  . /etc/os-release
  printf '%s' "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
}

apt_has_ubuntu_sources() {
  apt-get indextargets 2>/dev/null | grep -qE 'archive.ubuntu.com|security.ubuntu.com|ubuntu.com/ubuntu'
}

ensure_ubuntu_sources() {
  local sources_dir="/etc/apt/sources.list.d"
  local active="${sources_dir}/ubuntu.sources"
  local backup="${sources_dir}/ubuntu.sources.curtin.orig"
  local codename

  if apt_has_ubuntu_sources; then
    info "Ubuntu package sources are already enabled."
    return 0
  fi

  say "Ubuntu package sources are missing or disabled."
  info "That is why apt cannot find git, gh, or curl."

  if [[ -f "$backup" ]]; then
    info "Found backup file: ${backup}"
    if ask_yn "Restore official Ubuntu sources from that backup?" "y"; then
      sudo cp "$backup" "$active"
      return 0
    fi
  fi

  if ask_yn "Write a standard Ubuntu sources file now?" "y"; then
    codename="$(ubuntu_codename)"
    [[ -n "$codename" ]] || die "Could not detect the Ubuntu codename."
    sudo tee "$active" >/dev/null <<EOF
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: ${codename} ${codename}-updates ${codename}-backports
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: ${codename}-security
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
    return 0
  fi

  die "Cannot install packages until Ubuntu apt sources are enabled."
}

install_packages() {
  local missing=()
  have_cmd git  || missing+=(git)
  have_cmd gh   || missing+=(gh)
  have_cmd curl || missing+=(curl)
  have_cmd ssh  || missing+=(openssh-client)

  if [[ ${#missing[@]} -eq 0 ]]; then
    info "git, gh, curl, and ssh are already installed."
    return 0
  fi

  say "Installing missing packages: ${missing[*]}"
  if ! have_cmd apt-get; then
    die "This script installs packages with apt. Install ${missing[*]} yourself, then re-run."
  fi

  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" == "ubuntu" || "${ID_LIKE:-}" == *ubuntu* || "${ID_LIKE:-}" == *debian* ]]; then
      ensure_ubuntu_sources
    fi
  fi

  sudo apt-get update
  sudo apt-get install -y "${missing[@]}"
}

github_user_json() {
  local username="$1"
  curl -fsSL "https://api.github.com/users/${username}"
}

json_field() {
  local json="$1"
  local field="$2"
  python3 -c 'import json,sys; data=json.loads(sys.argv[1]); value=data.get(sys.argv[2]); print("" if value is None else value)' "$json" "$field"
}

collect_identity() {
  local username name email noreply profile_json profile_name profile_id profile_login
  local email_choice

  say "GitHub account details"
  username="$(ask "GitHub username")"
  username="${username#@}"

  if ! github_user_json "$username" >/tmp/setup-github-user.json 2>/dev/null; then
    rm -f /tmp/setup-github-user.json
    die "Could not look up GitHub user '${username}'. Check the username and your network, then re-run."
  fi

  profile_json="$(cat /tmp/setup-github-user.json)"
  rm -f /tmp/setup-github-user.json
  profile_login="$(json_field "$profile_json" login)"
  profile_id="$(json_field "$profile_json" id)"
  profile_name="$(json_field "$profile_json" name)"

  if [[ -z "$profile_login" || -z "$profile_id" ]]; then
    die "GitHub returned an incomplete profile for '${username}'."
  fi

  # Use the public profile name when set; otherwise fall back to the username.
  name="${profile_name:-$profile_login}"
  info "Found GitHub user: ${profile_login}"
  info "Git commit name (auto): ${name}"

  noreply="${profile_id}+${profile_login}@users.noreply.github.com"

  say "Git commit email"
  info "1) GitHub noreply email: ${noreply}"
  info "2) A different email from your GitHub account"
  email_choice="$(ask "Choose 1 or 2" "1")"
  case "$email_choice" in
    1) email="$noreply" ;;
    2) email="$(ask "Commit email")" ;;
    *) die "Please choose 1 or 2 for the commit email." ;;
  esac

  GITHUB_USERNAME="$profile_login"
  GIT_NAME="$name"
  GIT_EMAIL="$email"
}

configure_git_identity() {
  say "Saving Git identity"
  git config --global user.name "$GIT_NAME"
  git config --global user.email "$GIT_EMAIL"
  info "user.name=${GIT_NAME}"
  info "user.email=${GIT_EMAIL}"
}

ensure_ssh_dir() {
  mkdir -p "$SSH_DIR"
  chmod 700 "$SSH_DIR"
}

key_is_encrypted() {
  ! ssh-keygen -y -P "" -f "$SSH_KEY" >/dev/null 2>&1
}

load_ssh_key_if_needed() {
  if key_is_encrypted; then
    say "This SSH key has a passphrase. Unlocking it for this session."
    if [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
      eval "$(ssh-agent -s)" >/dev/null
    fi
    ssh-add "$SSH_KEY"
  fi
}

setup_ssh_key() {
  local passphrase="" passphrase2="" comment="$1"

  ensure_ssh_dir
  say "SSH key"

  if [[ -f "$SSH_KEY" ]]; then
    info "Found existing key: ${SSH_KEY}"
    if ask_yn "Reuse this existing SSH key?" "y"; then
      load_ssh_key_if_needed
      return 0
    fi
    if ! ask_yn "Create a new key and overwrite ${SSH_KEY}?" "n"; then
      die "SSH setup cancelled."
    fi
    rm -f "$SSH_KEY" "$SSH_PUB"
  fi

  if ask_yn "Protect the new SSH key with a passphrase?" "n"; then
    while true; do
      passphrase="$(ask_secret "SSH key passphrase")"
      passphrase2="$(ask_secret "Confirm passphrase")"
      if [[ -z "$passphrase" ]]; then
        printf '  Passphrase cannot be empty if you chose to use one.\n'
      elif [[ "$passphrase" != "$passphrase2" ]]; then
        printf '  Passphrases did not match. Try again.\n'
      else
        break
      fi
    done
  fi

  ssh-keygen -t ed25519 -C "$comment" -f "$SSH_KEY" -N "$passphrase"
  chmod 600 "$SSH_KEY"
  chmod 644 "$SSH_PUB"
  info "Created ${SSH_PUB}"
  load_ssh_key_if_needed
}

setup_ssh_config() {
  ensure_ssh_dir

  if [[ -f "$SSH_CONFIG" ]] && grep -qE '^[[:space:]]*Host[[:space:]]+github\.com([[:space:]]|$)' "$SSH_CONFIG"; then
    info "SSH config already has a github.com entry."
  else
    say "Writing GitHub SSH config"
    {
      [[ -f "$SSH_CONFIG" ]] && printf '\n'
      cat <<EOF
Host github.com
  HostName github.com
  User git
  IdentityFile ${SSH_KEY}
  IdentitiesOnly yes
EOF
    } >> "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
  fi

  touch "${SSH_DIR}/known_hosts"
  chmod 644 "${SSH_DIR}/known_hosts"
  if ! ssh-keygen -F github.com >/dev/null 2>&1; then
    info "Adding GitHub host keys to known_hosts"
    ssh-keyscan -t ed25519,ecdsa,rsa github.com >> "${SSH_DIR}/known_hosts" 2>/dev/null
    sort -u "${SSH_DIR}/known_hosts" -o "${SSH_DIR}/known_hosts"
  fi
}

gh_logged_in_user() {
  gh api user --jq .login 2>/dev/null || true
}

ensure_gh_login() {
  local current=""
  say "GitHub CLI login"

  current="$(gh_logged_in_user)"
  if [[ -n "$current" ]]; then
    info "Already logged in as ${current}"
    if [[ "$current" == "$GITHUB_USERNAME" ]] && ask_yn "Keep this GitHub CLI login?" "y"; then
      gh auth setup-git >/dev/null
      return 0
    fi
    if ask_yn "Log out and sign in again?" "y"; then
      gh auth logout --hostname "$GITHUB_HOST" || true
    else
      die "GitHub CLI is logged in as ${current}, but you entered ${GITHUB_USERNAME}."
    fi
  fi

  info "A browser login will start. Sign in as ${GITHUB_USERNAME}."
  gh auth login \
    --hostname "$GITHUB_HOST" \
    --git-protocol ssh \
    --web \
    --scopes "admin:public_key,admin:ssh_signing_key"

  current="$(gh_logged_in_user)"
  [[ "$current" == "$GITHUB_USERNAME" ]] || die "Logged in as '${current}', expected '${GITHUB_USERNAME}'."
  gh auth setup-git >/dev/null
  info "Logged in as ${current}"
}

ensure_gh_scopes() {
  if ! gh ssh-key list >/dev/null 2>&1; then
    say "GitHub CLI needs permission to manage SSH keys."
    gh auth refresh --hostname "$GITHUB_HOST" --scopes "admin:public_key,admin:ssh_signing_key"
  fi
}

local_pubkey_body() {
  awk '{print $1" "$2}' "$SSH_PUB"
}

github_has_key() {
  local key_type="$1"
  local body
  body="$(local_pubkey_body)"
  if [[ "$key_type" == "signing" ]]; then
    gh api user/ssh_signing_keys --jq '.[].key' | grep -Fqx "$body"
  else
    gh api user/keys --jq '.[].key' | grep -Fqx "$body"
  fi
}

upload_ssh_key() {
  local title="$1"
  local key_type="$2"

  if github_has_key "$key_type"; then
    info "GitHub already has this ${key_type} key."
    return 0
  fi

  gh ssh-key add "$SSH_PUB" --title "$title" --type "$key_type"
}

setup_signing() {
  local title="$1"
  local pubkey
  pubkey="$(local_pubkey_body)"

  say "Commit signing"
  upload_ssh_key "${title} signing" "signing"

  printf '%s %s\n' "$GIT_EMAIL" "$pubkey" > "$ALLOWED_SIGNERS"
  chmod 644 "$ALLOWED_SIGNERS"

  git config --global gpg.format ssh
  git config --global user.signingkey "$SSH_PUB"
  git config --global gpg.ssh.allowedSignersFile "$ALLOWED_SIGNERS"
  git config --global commit.gpgsign true
  git config --global tag.gpgsign true
  info "Future commits and tags will be signed with ${SSH_PUB}"
}

verify_setup() {
  local ssh_out tmpdir
  say "Checking the setup"

  ssh_out="$(ssh -o BatchMode=yes -T git@github.com 2>&1 || true)"
  if grep -q "successfully authenticated" <<<"$ssh_out"; then
    info "SSH login to GitHub works."
  else
    printf '%s\n' "$ssh_out"
    die "SSH authentication to GitHub failed."
  fi

  if git config --global --get commit.gpgsign | grep -qx true; then
    tmpdir="$(mktemp -d)"
    git -C "$tmpdir" init -q
    git -C "$tmpdir" commit --allow-empty -m "Verify SSH commit signing" -q
    if git -C "$tmpdir" verify-commit HEAD >/dev/null 2>&1; then
      info "Local commit signing works."
    else
      rm -rf "$tmpdir"
      die "Commit signing was enabled, but the test commit did not verify."
    fi
    rm -rf "$tmpdir"
  fi

  say "Done"
  info "GitHub user: ${GITHUB_USERNAME}"
  info "Git name:    $(git config --global user.name)"
  info "Git email:   $(git config --global user.email)"
  info "SSH key:     ${SSH_PUB}"
  info "gh status:"
  gh auth status
}

main() {
  local key_title enable_signing

  need_tty
  have_cmd python3 || die "python3 is required."

  say "GitHub laptop setup"
  info "This script installs tools if needed, then asks for your GitHub details."

  install_packages
  collect_identity
  configure_git_identity

  key_title="$(ask "Title for this SSH key on GitHub" "$(hostname)")"
  setup_ssh_key "$GIT_EMAIL"
  setup_ssh_config
  ensure_gh_login
  ensure_gh_scopes

  say "Uploading SSH authentication key"
  upload_ssh_key "$key_title" "authentication"

  if ask_yn "Enable signed commits on this laptop?" "y"; then
    setup_signing "$key_title"
    enable_signing="yes"
  else
    enable_signing="no"
  fi

  verify_setup
  info "Signed commits: ${enable_signing}"
}

main "$@"
