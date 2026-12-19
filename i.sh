#!/usr/bin/env bash
#
# i.sh — bootstrap tmux, vim, and shell configs on (almost) any Linux box
#        (full variant: refreshes the package index first, NO upgrades)
#
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/i.sh) && source ~/.bashrc
#
# What it does:
#   - Refreshes the package index (no upgrades) with the right package manager
#     (apt, dnf, yum, pacman, zypper, apk)
#   - Installs tmux and vim
#   - Installs a /usr/local/bin/nano wrapper so typing `nano` launches vi
#     (the real nano package is left installed, just shadowed)
#   - Downloads .tmux.conf, .vimrc, .bashrc from their respective repos
#   - Writes ~/.config/starship.toml from the copy embedded in this script
#     (set STARSHIP_CONF_URL to download a different one instead)
#   - Backs up any existing dotfiles to <file>.bak.<timestamp>
#   - Installs the CLI toolset used by the tmux/vim config: xclip, fzf, fd,
#     ripgrep, sesh and starship (package manager first, GitHub release
#     binary as fallback, official installer as a last resort for starship)
#   - Makes sure ~/.local/bin is on PATH in ~/.bashrc (BEFORE the starship
#     init runs, otherwise `command -v starship` fails and no prompt shows)
#   - Makes sure ~/.bashrc initialises starship (only if it doesn't already),
#     and wires ble.sh in correctly if it is installed
#   - Safe to re-run (idempotent)

set -euo pipefail

# Fully non-interactive apt installs (no debconf prompts, no confirmation)
export DEBIAN_FRONTEND=noninteractive

# ~/.local/bin holds fallback binaries (sesh, starship, etc). Make sure it's on
# PATH for the rest of this script's run, so `command -v` and verify() find it.
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

TMUX_CONF_URL="https://raw.githubusercontent.com/fadedreams/tmux/refs/heads/main/tmux.conf"
VIMRC_URL="https://raw.githubusercontent.com/fadedreams/vimrc/refs/heads/main/.vimrc"
BASHRC_URL="https://raw.githubusercontent.com/fadedreams/bashrc/refs/heads/main/.bashrc"

# Optional: set to a URL to download starship.toml instead of using the embedded copy
STARSHIP_CONF_URL="${STARSHIP_CONF_URL:-}"

TS="$(date +%Y%m%d-%H%M%S)"

log()  { printf '\033[1;32m[+] %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
err()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---- sudo helper ------------------------------------------------------
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if have sudo; then
    SUDO="sudo"
  else
    err "Not running as root and sudo is not installed. Re-run as root."
    exit 1
  fi
fi

# ---- downloader -------------------------------------------------------
# fetch <url> <dest>
fetch() {
  if have curl; then
    curl -fsSL "$1" -o "$2"
  elif have wget; then
    wget -qO "$2" "$1"
  else
    err "Neither curl nor wget is available."
    return 1
  fi
}

# fetch_stdout <url>
fetch_stdout() {
  if have curl; then
    curl -fsSL "$1"
  elif have wget; then
    wget -qO- "$1"
  else
    return 1
  fi
}

# ---- package manager detection ---------------------------------------
PM=""
detect_pm() {
  if   have apt-get; then PM="apt"
  elif have dnf;     then PM="dnf"
  elif have yum;     then PM="yum"
  elif have pacman;  then PM="pacman"
  elif have zypper;  then PM="zypper"
  elif have apk;     then PM="apk"
  else
    err "No supported package manager found (apt, dnf, yum, pacman, zypper, apk)."
    exit 1
  fi
  log "Detected package manager: $PM"
}

# ---- refresh package index (no upgrades) ------------------------------
pm_update() {
  log "Refreshing package index ($PM) — no upgrades..."
  case "$PM" in
    apt)
      $SUDO apt-get update -y </dev/null
      ;;
    dnf)
      # `dnf check-update` returns exit code 100 when updates exist, so use makecache
      $SUDO dnf -y makecache </dev/null
      ;;
    yum)
      $SUDO yum -y makecache </dev/null
      ;;
    pacman)
      $SUDO pacman -Sy --noconfirm </dev/null
      ;;
    zypper)
      $SUDO zypper --non-interactive refresh </dev/null
      ;;
    apk)
      $SUDO apk update </dev/null
      ;;
  esac
  return 0
}

# ---- install a single package ----------------------------------------
# pm_install <pkg> ; returns non-zero if it fails (so callers can fall back)
pm_install() {
  case "$PM" in
    apt)    $SUDO apt-get install -y --no-install-recommends "$@" </dev/null ;;
    dnf)    $SUDO dnf install -y "$@" </dev/null ;;
    yum)    $SUDO yum install -y "$@" </dev/null ;;
    pacman) $SUDO pacman -S --noconfirm --needed "$@" </dev/null ;;
    zypper) $SUDO zypper --non-interactive install "$@" </dev/null ;;
    apk)    $SUDO apk add "$@" </dev/null ;;
  esac
}

# Map a logical tool name to the distro's package name
pkg_name() {
  case "$1" in
    vim)
      case "$PM" in
        dnf|yum) echo "vim-enhanced" ;;
        *)       echo "vim" ;;
      esac ;;
    fd)
      case "$PM" in
        apt|dnf|yum) echo "fd-find" ;;
        *)           echo "fd" ;;
      esac ;;
    *) echo "$1" ;;
  esac
}

# ---- architecture ----------------------------------------------------
UNAME_M="$(uname -m)"
case "$UNAME_M" in
  x86_64|amd64)  UNAME_M="x86_64";  GOARCH="amd64" ;;
  aarch64|arm64) UNAME_M="aarch64"; GOARCH="arm64" ;;
  *)             GOARCH="$UNAME_M" ;;
esac

# ---- GitHub release fallback -----------------------------------------
# gh_asset_url <owner/repo> <ERE pattern>
gh_asset_url() {
  fetch_stdout "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | grep -o '"browser_download_url": *"[^"]*"' \
    | sed 's/.*: *"//; s/"$//' \
    | grep -E "$2" \
    | head -n1
}

# install_from_release <binary> <owner/repo> <ERE pattern>
install_from_release() {
  local bin="$1" repo="$2" pattern="$3" url tmp found
  log "Falling back to GitHub release for $bin ($repo)..."
  url="$(gh_asset_url "$repo" "$pattern" || true)"
  if [ -z "$url" ]; then
    warn "Could not find a release asset for $bin (arch: $UNAME_M). Skipping."
    return 1
  fi
  tmp="$(mktemp -d)"
  if ! fetch "$url" "$tmp/asset.tar.gz"; then
    warn "Download failed for $bin."
    rm -rf "$tmp"
    return 1
  fi
  tar -xzf "$tmp/asset.tar.gz" -C "$tmp" 2>/dev/null || {
    warn "Could not extract archive for $bin."
    rm -rf "$tmp"
    return 1
  }
  found="$(find "$tmp" -type f -name "$bin" | head -n1)"
  if [ -z "$found" ]; then
    warn "Binary '$bin' not found inside the archive."
    rm -rf "$tmp"
    return 1
  fi
  mkdir -p "$HOME/.local/bin"
  install -m 0755 "$found" "$HOME/.local/bin/$bin"
  rm -rf "$tmp"
  log "Installed $bin to ~/.local/bin/$bin"
}

# ---- tool installers -------------------------------------------------
install_base() {
  # curl is needed for the release fallbacks; tar/gzip for extraction
  for t in curl tar gzip; do
    have "$t" || pm_install "$t" || warn "Could not install $t"
  done
  for t in tmux vim; do
    if have "$t"; then
      log "$t already installed"
    else
      log "Installing $t..."
      pm_install "$(pkg_name "$t")" || err "Failed to install $t"
    fi
  done
}

# ---- nano -> vi wrapper ----------------------------------------------
# /usr/local/bin precedes /usr/bin in PATH on all major distros, so this
# shadows the real nano without touching the package.
install_nano_wrapper() {
  local dest="/usr/local/bin/nano" tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<'EOF'
#!/bin/sh
# nano -> vi wrapper (installed by i.sh)
if command -v vi >/dev/null 2>&1; then
  exec vi "$@"
else
  exec vim "$@"
fi
EOF

  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    log "nano wrapper already up to date"
  else
    $SUDO mkdir -p /usr/local/bin
    $SUDO install -m 0755 "$tmp" "$dest"
    log "Installed $dest -> vi"
  fi
  rm -f "$tmp"

  hash -r 2>/dev/null || true
}

install_xclip() {
  if have xclip; then log "xclip already installed"; return 0; fi
  log "Installing xclip..."
  pm_install xclip || warn "xclip not available; clipboard integration may not work"
}

install_fzf() {
  if have fzf; then log "fzf already installed"; return 0; fi
  log "Installing fzf..."
  pm_install fzf && return 0
  install_from_release fzf "junegunn/fzf" "linux_${GOARCH}\.tar\.gz$" || true
}

install_fd() {
  if have fd; then log "fd already installed"; return 0; fi
  if have fdfind; then
    log "fd-find already installed, linking fdfind -> fd"
    mkdir -p "$HOME/.local/bin"
    ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
    return 0
  fi
  log "Installing fd..."
  if pm_install "$(pkg_name fd)"; then
    # Debian/Ubuntu ship the binary as `fdfind`
    if ! have fd && have fdfind; then
      mkdir -p "$HOME/.local/bin"
      ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
    fi
    return 0
  fi
  install_from_release fd "sharkdp/fd" "${UNAME_M}-unknown-linux-(musl|gnu)\.tar\.gz$" || true
}

install_ripgrep() {
  if have rg; then log "ripgrep already installed"; return 0; fi
  log "Installing ripgrep..."
  pm_install ripgrep && return 0
  install_from_release rg "BurntSushi/ripgrep" "${UNAME_M}-unknown-linux-(musl|gnu)\.tar\.gz$" || true
}

install_sesh() {
  if have sesh; then log "sesh already installed"; return 0; fi
  install_from_release sesh "joshmedeski/sesh" "[Ll]inux_(${UNAME_M}|${GOARCH})\.tar\.gz$" || true
}

# starship: package manager -> GitHub release -> official installer
install_starship() {
  if have starship; then log "starship already installed"; return 0; fi
  log "Installing starship..."
  pm_install starship && return 0
  install_from_release starship "starship/starship" "${UNAME_M}-unknown-linux-musl\.tar\.gz$" && return 0
  warn "Trying the official starship installer..."
  mkdir -p "$HOME/.local/bin"
  fetch_stdout "https://starship.rs/install.sh" \
    | sh -s -- -y -b "$HOME/.local/bin" </dev/null \
    || warn "Could not install starship"
  return 0
}

# ---- dotfiles --------------------------------------------------------
# place_file <src-tmp> <dest>: skip if identical, otherwise back up and replace
place_file() {
  local tmp="$1" dest="$2"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if cmp -s "$tmp" "$dest" 2>/dev/null; then
      log "$dest is already up to date"
      rm -f "$tmp"
      return 0
    fi
    cp -p "$dest" "$dest.bak.$TS"
    warn "Backed up existing $dest -> $dest.bak.$TS"
  fi
  mv "$tmp" "$dest"
  chmod 644 "$dest"
  log "Installed $dest"
}

# install_dotfile <url> <dest>
install_dotfile() {
  local url="$1" dest="$2" tmp
  tmp="$(mktemp)"
  if ! fetch "$url" "$tmp"; then
    err "Failed to download $url"
    rm -f "$tmp"
    return 1
  fi
  place_file "$tmp" "$dest"
}

# ---------------------------------------------------------------------------
# starship.toml: embedded in this script by default.
#   Set STARSHIP_CONF_URL=... to download a different one instead.
#   NOTE: bash only draws `right_format` when ble.sh is loaded; without it
#   those modules (e.g. cmd_duration, time) are silently not shown.
# ---------------------------------------------------------------------------
install_starship_config() {
  local dest="$HOME/.config/starship.toml" tmp
  mkdir -p "$HOME/.config"
  tmp="$(mktemp)"

  if [ -n "$STARSHIP_CONF_URL" ]; then
    if ! fetch "$STARSHIP_CONF_URL" "$tmp"; then
      warn "Could not download $STARSHIP_CONF_URL. Starship will use its defaults."
      rm -f "$tmp"
      return 0
    fi
  else
    cat > "$tmp" <<'STARSHIP_TOML'
"$schema" = "https://starship.rs/config-schema.json"
add_newline = true
scan_timeout = 100          # ms, default is 30
command_timeout = 500       # ms. Lowered from 2000 so slow modules fail fast instead of stalling the prompt.
                            # Profile with: STARSHIP_LOG=trace starship timings

# Line 1: os + ssh identity + path + git + badges (proxy, prod, .env, vault, awsume) + jobs + shlvl + sudo + status
# Line 2: languages + infra contexts + shell + prompt character
#
# Prompt-cost notes:
#   - Every [custom.*] module forks `sh` on every prompt, and any that call git are the slowest.
#     Prefer native modules ([env_var.*], [git_status], ...) where one fits.
#   - vault and awsume are [env_var.*] modules (no fork). dotenv is gated on a .env file existing
#     (detect_files), so it only runs git in directories that actually contain one.
#   - Removed: custom.git_stash (git_status' $stashed covers it), custom.sshkeys and
#     custom.gituser (forked ssh-add / git on every prompt, never shown).
#   - Removed for speed/noise: $package, $buf, $helm, $pulumi

#lines
format = """
$os($username$hostname )$directory$git_branch$git_commit$git_state$git_status$git_metrics\
${custom.proxy}${custom.production}${custom.dotenv}${env_var.vault}${env_var.awsume}\
$jobs$shlvl$sudo$status\
$nodejs$deno$rust$golang$php$java$ruby$python${custom.venv_name}$nix_shell\
$docker_context$container$terraform$kubernetes$aws$gcloud$shell\
$line_break$character"""

# 1 line
#format = """
#$os($username$hostname )$directory$git_branch$git_commit$git_state$git_status$git_metrics${custom.proxy}${custom.production}${custom.dotenv}${env_var.vault}${env_var.awsume}$jobs$shlvl$sudo$status\
#$nodejs$deno$rust$golang$php$java$ruby$python${custom.venv_name}$nix_shell$docker_context$container$terraform$kubernetes$aws$gcloud$shell$character"""

# Command duration and clock on the right
right_format = "$cmd_duration$time"

# Shown on continuation lines of multiline commands
continuation_prompt = "[│](dimmed cyan) "

# ─── Layout helpers ──────────────────────────────────────────────

[os]
disabled = false
format = "[$symbol]($style)"
style = "bold blue"

[os.symbols]
Ubuntu = "󰕈 "
Debian = "󰣚 "
Fedora = "󰣛 "
NixOS = "󱄅 "
Artix = "󰣇 "
Arch = "󰣇 "
CachyOS = "󰣇 "
Linux = "󰌽 "
Macos = " "
Windows = "󰍲 "

[username]
show_always = false
format = "[$user]($style)"
style_user = "bold yellow"
style_root = "bold red"

[hostname]
ssh_only = true
trim_at = "."
format = "[@$hostname](bold yellow)"

[directory]
format = "[$path]($style)[$read_only]($read_only_style) "
style = "bold cyan"
truncation_length = 3
truncation_symbol = "…/"
truncate_to_repo = false
fish_style_pwd_dir_length = 1
repo_root_style = "bold underline cyan"
before_repo_root_style = "dimmed cyan"
read_only = " 󰌾"
read_only_style = "red"

[directory.substitutions]
"Documents" = "󰈙 "
"Downloads" = "󰉍 "
"projects" = "󰲋 "
# Replace with your own frequently used paths:
"~/work/company-monorepo" = "󰏗 mono"

# ─── Git ─────────────────────────────────────────────────────────

[git_branch]
symbol = ""
format = "[$branch](bold purple) "
truncation_length = 20
truncation_symbol = "…"

[git_commit]
only_detached = true
tag_disabled = false
tag_symbol = "󰓹 "
format = "[$hash$tag]($style) "
style = "bold purple"

[git_state]
format = '\([$state( $progress_current/$progress_total)]($style)\) '
style = "bold yellow"

[git_status]
format = "($ahead_behind$staged$modified$untracked$deleted$conflicted$stashed)"
ahead = "[⇡$count ](bold cyan)"
behind = "[⇣$count ](bold cyan)"
diverged = "[⇡$ahead_count⇣$behind_count ](bold cyan)"
staged = "[+$count ](bold green)"
modified = "[●$count ](bold yellow)"
untracked = "[?$count ](bold white)"
deleted = "[✘$count ](bold red)"
conflicted = "[⚡$count ](bold red)"
stashed = "[≡$count ](bold cyan)"

# +N/-N line counts are expensive in large repos, so disabled by default.
# Set disabled = false for a "detailed" preset.
[git_metrics]
disabled = true
added_style = "bold green"
deleted_style = "bold red"
only_nonzero_diffs = true
format = '([+$added]($added_style) )([-$deleted]($deleted_style) )'

# ─── Languages / runtimes ────────────────────────────────────────

[nodejs]
symbol = "󰎙 "
format = "[$symbol$version](bold green) "

[deno]
symbol = "🦕 "
format = "[$symbol$version](bold green) "

[rust]
symbol = "󱘗 "
format = "[$symbol$version](bold red) "

[golang]
symbol = "󰟓 "
format = "[$symbol$version](bold cyan) "

[php]
symbol = "󰌟 "
format = "[$symbol$version](bold purple) "

[java]
symbol = "󰬷 "
format = "[$symbol$version](bold red) "

[ruby]
symbol = "󰴭 "
format = "[$symbol$version](bold red) "

# Version only: the venv name is shown by custom.venv_name
[python]
symbol = "󱔎 "
format = "[$symbol$version](bold yellow) "
version_format = "v${raw}"

[nix_shell]
symbol = "󱄅 "
format = "[$symbol$state( \\($name\\))]($style) "
style = "bold blue"

# ─── Infra / cloud ───────────────────────────────────────────────

[docker_context]
symbol = "󰡨 "
format = "[$symbol$context](bold blue) "
only_with_files = true

[container]
disabled = false
symbol = "⬢ "
format = "[$symbol$name]($style) "
style = "bold red"

[terraform]
symbol = "󱁢 "
format = "[$symbol$workspace]($style) "
style = "bold purple"

[kubernetes]
disabled = false
symbol = "󱃾 "
format = "[$symbol$context( \\($namespace\\))]($style) "
style = "bold blue"

# First matching rule wins, so keep prod before staging.
# Patterns are anchored to word boundaries (start/end or one of - _ . : / @),
# so "prod", "eu-prod" and "prod-cluster" match but "product" or "reproduce" do not.
[[kubernetes.contexts]]
context_pattern = '(^|[-_.:/@])prod(uction)?($|[-_.:/@])'
style = "bold white bg:red"
symbol = "󱃾 PROD "

[[kubernetes.contexts]]
context_pattern = '(^|[-_.:/@])stag(e|ing)?($|[-_.:/@])'
style = "bold yellow"
symbol = "󱃾 STAGE "

[aws]
symbol = "󰸏 "
format = '[$symbol$profile( \($region\))]($style) '
style = "bold yellow"

[aws.profile_aliases]
company-production = "PROD"
company-staging = "stage"

[gcloud]
symbol = "󰊭 "
format = '[$symbol$active( \($region\))( @$project)]($style) '
style = "bold blue"

# ─── Env-var badges (native, no process spawn) ───────────────────

# Badge when VAULT_TOKEN is exported (the token itself is never printed)
[env_var.vault]
description = "Badge when VAULT_TOKEN is exported"
variable = "VAULT_TOKEN"
symbol = "󰦝 "
style = "bold yellow"
format = "[${symbol}vault]($style) "

# $aws already shows the profile, so this is only an unmistakable warning
[env_var.awsume]
description = "Warning badge when an awsume session is active"
variable = "AWSUME_EXPIRATION"
symbol = "󰸏 "
style = "bold red"
format = "[${symbol}ASSUMED]($style) "

# ─── Custom modules (each one forks sh per prompt, keep these few) ─

[custom.venv_name]
description = "Active Python venv name (parent dir name for .venv/venv)"
when = '[ -n "$VIRTUAL_ENV" ]'
command = '''
n=$(basename "$VIRTUAL_ENV")
if [ "$n" = ".venv" ] || [ "$n" = "venv" ]; then
  n=$(basename "$(dirname "$VIRTUAL_ENV")")
fi
printf '%s' "$n"
'''
shell = ["sh"]
symbol = "󰌠 "
style = "bold yellow"
format = "[\\($symbol$output\\)]($style) "

# Warns when a .env exists inside a Git repo and is NOT ignored.
# detect_files skips the module (and its shell) in directories without a .env;
# when it is present, a single `git check-ignore` does the work:
#   exit 0 = ignored, 1 = not ignored, 128 = not a repo  -> only 1 warns
[custom.dotenv]
description = "Warn when .env exists and is not ignored"
detect_files = [".env"]
when = 'test -f .env && { git check-ignore -q .env 2>/dev/null; [ $? -eq 1 ]; }'
shell = ["sh"]
symbol = "⚠ TRACKED .env"
style = "bold white bg:#8b1e2d"
format = "[ $symbol ]($style) "

[custom.proxy]
description = "Red badge whenever an HTTP/HTTPS/ALL proxy is exported"
# Checks both upper- and lower-case forms; curl, pip, apt etc. read the lowercase ones
when = '[ -n "${HTTPS_PROXY}${HTTP_PROXY}${ALL_PROXY}${https_proxy}${http_proxy}${all_proxy}" ]'
# Print the active proxy with scheme and credentials stripped, e.g. "proxy.corp:3128"
command = '''
p="${HTTPS_PROXY:-${HTTP_PROXY:-${ALL_PROXY:-${https_proxy:-${http_proxy:-${all_proxy}}}}}}"
printf '%s' "$p" | sed -E 's#^[A-Za-z0-9+.-]+://##; s#^[^@/]*@##; s#/+$##'
'''
shell = ["sh"]
symbol = "󰒍 "
style = "bold red"
format = "[$symbol$output]($style) "

# Matches whole words only: prod / production, optionally joined to other words with - _ . : /
# e.g. "prod", "eu-prod", "company-production", "prod_db" match; "product", "reproduce" do not.
# Case-sensitive, like the original.
[custom.production]
description = "Production environment warning"
when = '''
for v in "$ENVIRONMENT" "$AWS_PROFILE" "$AWSUME_PROFILE" "$TF_WORKSPACE"; do
  case "$v" in
    prod|production|\
    prod[-_.:/]*|production[-_.:/]*|\
    *[-_.:/]prod|*[-_.:/]production|\
    *[-_.:/]prod[-_.:/]*|*[-_.:/]production[-_.:/]*) exit 0 ;;
  esac
done
exit 1
'''
command = "printf PROD"
shell = ["sh"]
symbol = "󰐥 "
style = "bold white bg:#8b1e2d"
format = "[ $symbol$output ]($style) "

# ─── Shell state ─────────────────────────────────────────────────

[jobs]
symbol = "󰒓 "
number_threshold = 1
format = "[$symbol$number]($style) "
style = "bold yellow"

[shlvl]
disabled = false
threshold = 2
symbol = "↕"
format = "[$symbol$shlvl]($style) "
style = "bold yellow"

[shell]
disabled = false
bash_indicator = ""
fish_indicator = "fish "
zsh_indicator = ""
format = "[$indicator]($style)"
style = "dimmed white"

# Shield instead of key
[sudo]
disabled = false
symbol = "󰒃 "
format = "[$symbol]($style)"
style = "bold red"

[cmd_duration]
min_time = 1000
show_notifications = false
format = " [$duration](bold yellow)"

[time]
disabled = false
time_format = "%H:%M"
format = " [$time](dimmed white)"

[status]
disabled = false
symbol = "󰅙 "
format = "[$symbol$status]($style) "
style = "bold red"
recognize_signal_code = true
map_symbol = true
pipestatus = true
pipestatus_separator = "│"
pipestatus_format = '\[$pipestatus\] => [$symbol$status]($style) '

[character]
success_symbol = "[❯](green)"
error_symbol = "[❯](red)"
vimcmd_symbol = "[❮](blue)"
format = "$symbol "
STARSHIP_TOML

    # Sanity check: the embedded copy must not have been truncated
    if ! grep -q '^\[character\]' "$tmp"; then
      err "Embedded starship.toml looks truncated; skipping starship config."
      rm -f "$tmp"
      return 0
    fi
  fi

  place_file "$tmp" "$dest"

  if grep -q '^right_format' "$dest" && [ ! -f "$HOME/.local/share/blesh/ble.sh" ]; then
    warn "starship.toml uses right_format but ble.sh is not installed: right-side modules will not show in plain bash."
  fi
}

# ---- ~/.bashrc wiring ---------------------------------------------------
# Must run AFTER the .bashrc dotfile is installed, since that step replaces
# ~/.bashrc. Every step is idempotent.

# Put ~/.local/bin on PATH at the TOP of ~/.bashrc, unless the file already
# exports it somewhere. Without this, `command -v starship` in .bashrc fails
# when starship lives in ~/.local/bin, and the prompt silently never loads.
ensure_local_bin_path() {
  local rc="$HOME/.bashrc" tmp
  [ -f "$rc" ] || touch "$rc"

  if grep -qE 'PATH=.*\.local/bin' "$rc" || grep -q '# >>> local-bin-path >>>' "$rc"; then
    log "~/.local/bin already on PATH in $rc"
    return 0
  fi

  tmp="$(mktemp)"
  {
    cat <<'EOF'
# >>> local-bin-path >>>
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
# <<< local-bin-path <<<

EOF
    cat "$rc"
  } > "$tmp"
  mv "$tmp" "$rc"
  chmod 644 "$rc"
  log "Added ~/.local/bin PATH block to top of $rc"
}

# ble.sh (optional, only if installed): loader at the TOP, starship init in the
# body (only if .bashrc doesn't already have it; placed BEFORE ble-attach),
# and ble-attach as the very LAST thing.
configure_shell_extras() {
  local rc="$HOME/.bashrc" tmp block
  local blesh="$HOME/.local/share/blesh/ble.sh"
  local has_ble=0 has_starship=0

  [ -f "$blesh" ] && has_ble=1
  have starship && has_starship=1
  [ -f "$rc" ] || touch "$rc"

  # 1) ble.sh loader at the TOP (with --noattach)
  if [ "$has_ble" -eq 1 ] && ! grep -q '# >>> blesh-load >>>' "$rc"; then
    tmp="$(mktemp)"
    {
      cat <<'EOF'
# >>> blesh-load >>>
[[ $- == *i* && -f ~/.local/share/blesh/ble.sh ]] && source ~/.local/share/blesh/ble.sh --noattach
# <<< blesh-load <<<

EOF
      cat "$rc"
    } > "$tmp"
    mv "$tmp" "$rc"
    chmod 644 "$rc"
    log "Added ble.sh loader to top of $rc"
  fi

  # 2) starship init, only if .bashrc doesn't initialise it already
  if [ "$has_starship" -eq 1 ]; then
    if grep -q 'starship init bash' "$rc"; then
      log "starship init already present in $rc"
    else
      block='
# >>> starship >>>
if [[ $- == *i* ]] && command -v starship >/dev/null 2>&1; then
  eval "$(starship init bash)"
fi
# <<< starship <<<'
      tmp="$(mktemp)"
      if grep -q 'ble-attach' "$rc"; then
        # starship must come BEFORE ble-attach
        awk -v blk="$block" '/ble-attach/ && !done {print blk; done=1} {print}' "$rc" > "$tmp"
      else
        { cat "$rc"; printf '%s\n' "$block"; } > "$tmp"
      fi
      mv "$tmp" "$rc"
      chmod 644 "$rc"
      log "Added starship init to $rc"
    fi
  else
    warn "starship binary not found; skipping prompt init"
  fi

  # 3) ble-attach must be the very LAST thing (after starship)
  if [ "$has_ble" -eq 1 ] && ! grep -q 'ble-attach' "$rc"; then
    cat >> "$rc" <<'EOF'

# >>> blesh-attach >>>
[[ ${BLE_VERSION-} ]] && ble-attach
# <<< blesh-attach <<<
EOF
    log "Added ble-attach to end of $rc"
  fi
}

# ---- verify ----------------------------------------------------------
verify() {
  log "Verifying installation..."
  local missing=0
  for t in tmux vim xclip fzf fd rg sesh starship; do
    if have "$t"; then
      printf '  \033[1;32mok\033[0m   %s -> %s\n' "$t" "$(command -v "$t")"
    else
      printf '  \033[1;31mmiss\033[0m %s\n' "$t"
      missing=1
    fi
  done
  if [ -x /usr/local/bin/nano ]; then
    printf '  \033[1;32mok\033[0m   nano -> %s (wrapper to vi)\n' "$(command -v nano)"
  else
    printf '  \033[1;31mmiss\033[0m nano wrapper\n'
    missing=1
  fi
  for f in "$HOME/.tmux.conf" "$HOME/.vimrc" "$HOME/.bashrc" "$HOME/.config/starship.toml"; do
    if [ -f "$f" ]; then
      printf '  \033[1;32mok\033[0m   %s\n' "$f"
    else
      printf '  \033[1;31mmiss\033[0m %s\n' "$f"
      missing=1
    fi
  done
  if grep -q 'starship init bash' "$HOME/.bashrc" 2>/dev/null; then
    printf '  \033[1;32mok\033[0m   starship init in ~/.bashrc\n'
  else
    printf '  \033[1;31mmiss\033[0m starship init in ~/.bashrc\n'
    missing=1
  fi
  if grep -qE 'PATH=.*\.local/bin' "$HOME/.bashrc" 2>/dev/null; then
    printf '  \033[1;32mok\033[0m   ~/.local/bin PATH export in ~/.bashrc\n'
  else
    printf '  \033[1;31mmiss\033[0m ~/.local/bin PATH export in ~/.bashrc\n'
    missing=1
  fi
  if [ "$missing" -eq 1 ]; then
    warn "Some items are missing (see above)."
  else
    log "Everything is in place."
  fi
}

# ---- main ------------------------------------------------------------
main() {
  detect_pm
  pm_update
  install_base
  install_nano_wrapper
  install_xclip
  install_fzf
  install_fd
  install_ripgrep
  install_sesh
  install_starship

  install_dotfile "$TMUX_CONF_URL" "$HOME/.tmux.conf"
  install_dotfile "$VIMRC_URL"     "$HOME/.vimrc"
  install_dotfile "$BASHRC_URL"    "$HOME/.bashrc"
  install_starship_config

  ensure_local_bin_path
  configure_shell_extras

  verify

  log "Done. Run 'source ~/.bashrc' or open a new shell, then start tmux."
}

main "$@"
