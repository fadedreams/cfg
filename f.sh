#!/usr/bin/env bash
#
# f.sh — bootstrap tmux, vim, and shell configs on (almost) any Linux box
#        (fast variant: NO package index refresh, NO upgrades)
#
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/f.sh) && source ~/.bashrc
#
# What it does:
#   - Installs tmux and vim with the right package manager
#     (apt, dnf, yum, pacman, zypper, apk). No index refresh, no upgrades.
#   - Installs a /usr/local/bin/nano wrapper so typing `nano` launches vi
#     (the real nano package is left installed, just shadowed)
#   - Downloads .tmux.conf, .vimrc, .bashrc from their respective repos
#   - Backs up any existing dotfiles to <file>.bak.<timestamp>
#   - Installs the CLI toolset used by the tmux/vim config: xclip, fzf, fd,
#     ripgrep, sesh and starship (package manager first, GitHub release
#     binary as fallback, official installer as a last resort for starship)
#   - Makes sure ~/.local/bin is on PATH in ~/.bashrc (BEFORE the starship
#     init runs, otherwise `command -v starship` fails and no prompt shows)
#   - Makes sure ~/.bashrc initialises starship (only if it doesn't already)
#   - Writes ~/.config/starship.toml (existing one is backed up first)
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

TS="$(date +%Y%m%d-%H%M%S)"

log()  { printf '\033[1;32m[+] %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
err()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Privileges
# ---------------------------------------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif have sudo; then
  SUDO="sudo"
else
  SUDO=""
  warn "Not root and sudo not found; package installs will likely fail."
fi

# ---------------------------------------------------------------------------
# Package manager detection
# ---------------------------------------------------------------------------
PM=""
if   have apt-get; then PM="apt"
elif have dnf;     then PM="dnf"
elif have yum;     then PM="yum"
elif have pacman;  then PM="pacman"
elif have zypper;  then PM="zypper"
elif have apk;     then PM="apk"
else
  warn "No supported package manager found; will only use binary fallbacks."
fi

pkg_install() {
  case "$PM" in
    apt)    $SUDO apt-get install -y --no-install-recommends "$@" </dev/null ;;
    dnf)    $SUDO dnf install -y "$@" </dev/null ;;
    yum)    $SUDO yum install -y "$@" </dev/null ;;
    pacman) $SUDO pacman -S --noconfirm --needed "$@" </dev/null ;;
    zypper) $SUDO zypper --non-interactive install "$@" </dev/null ;;
    apk)    $SUDO apk add "$@" </dev/null ;;
    *)      return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Downloader
# ---------------------------------------------------------------------------
fetch() {  # fetch <url> <dest>
  local url="$1" dest="$2"
  if have curl; then
    curl -fsSL "$url" -o "$dest"
  elif have wget; then
    wget -qO "$dest" "$url"
  else
    err "Neither curl nor wget is available."
    return 1
  fi
}

fetch_stdout() {  # fetch_stdout <url>
  if have curl; then
    curl -fsSL "$1"
  elif have wget; then
    wget -qO- "$1"
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Architecture
# ---------------------------------------------------------------------------
case "$(uname -m)" in
  x86_64|amd64)   ARCH_GO="amd64"; ARCH_RUST="x86_64";  ARCH_SESH="x86_64" ;;
  aarch64|arm64)  ARCH_GO="arm64"; ARCH_RUST="aarch64"; ARCH_SESH="arm64"  ;;
  *)              ARCH_GO="";      ARCH_RUST="";        ARCH_SESH=""       ;;
esac

# ---------------------------------------------------------------------------
# GitHub release binary fallback
#   gh_install <owner/repo> <asset-regex> <binary-name>
# ---------------------------------------------------------------------------
gh_install() {
  local repo="$1" pattern="$2" bin="$3"
  local api="https://api.github.com/repos/${repo}/releases/latest"
  local url tmp found

  url="$(fetch_stdout "$api" 2>/dev/null \
    | grep -Eo '"browser_download_url": *"[^"]+"' \
    | cut -d'"' -f4 \
    | grep -E "$pattern" \
    | head -n1 || true)"

  if [ -z "$url" ]; then
    warn "Could not find a release asset for $bin ($repo)."
    return 1
  fi

  tmp="$(mktemp -d)"
  if ! fetch "$url" "$tmp/asset"; then
    rm -rf "$tmp"
    return 1
  fi

  mkdir -p "$HOME/.local/bin"
  case "$url" in
    *.tar.gz|*.tgz) tar -xzf "$tmp/asset" -C "$tmp" ;;
    *.zip)          unzip -q "$tmp/asset" -d "$tmp" ;;
    *)              cp "$tmp/asset" "$tmp/$bin" ;;
  esac

  found="$(find "$tmp" -type f -name "$bin" | head -n1 || true)"
  if [ -z "$found" ]; then
    warn "Binary '$bin' not found inside downloaded archive."
    rm -rf "$tmp"
    return 1
  fi

  install -m 0755 "$found" "$HOME/.local/bin/$bin"
  rm -rf "$tmp"
  log "Installed $bin to ~/.local/bin"
}

# ---------------------------------------------------------------------------
# Dotfile install with backup
# ---------------------------------------------------------------------------
install_dotfile() {  # install_dotfile <url> <dest>
  local url="$1" dest="$2" tmp
  tmp="$(mktemp)"
  if ! fetch "$url" "$tmp"; then
    warn "Failed to download $url"
    rm -f "$tmp"
    return 1
  fi

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if cmp -s "$tmp" "$dest" 2>/dev/null; then
      log "$dest already up to date"
      rm -f "$tmp"
      return 0
    fi
    mv "$dest" "${dest}.bak.${TS}"
    log "Backed up existing $dest -> ${dest}.bak.${TS}"
  fi

  mv "$tmp" "$dest"
  chmod 644 "$dest"
  log "Installed $dest"
}

# ---------------------------------------------------------------------------
# starship.toml (~/.config/starship.toml), with backup
#   NOTE: no right_format on purpose. In bash, a right prompt only works with
#   ble.sh loaded; without it those modules would silently disappear.
# ---------------------------------------------------------------------------
install_starship_config() {
  local dest="$HOME/.config/starship.toml" tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<'STARSHIP_EOF'
"$schema" = 'https://starship.rs/config-schema.json'
add_newline = true

format = "$directory$os$git_branch$git_status$nodejs$rust$golang$php$python$docker_context$cmd_duration$status$character"

[os]
disabled = true
format = "[$symbol](blue) "

[os.symbols]
Ubuntu = "󰕈"
Artix = "󰣇"
Arch = "󰣇"
CachyOS = "󰣇"
Macos = ""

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
"Downloads" = " "
"projects" = "󰲋 "
# Replace with your own frequently used paths:
"~/work/company-monorepo" = "󰏗 mono"

[git_branch]
symbol = ""
format = "[$symbol $branch](bold purple) "
truncation_length = 20
truncation_symbol = "…"

[git_status]
format = "($ahead_behind$staged$modified$untracked$deleted$conflicted)"
ahead = "[⇡$count ](bold cyan)"
behind = "[⇣$count ](bold cyan)"
diverged = "[⇡$ahead_count⇣$behind_count ](bold cyan)"
staged = "[+$count ](bold green)"
modified = "[●$count ](bold yellow)"
untracked = "[?$count ](bold white)"
deleted = "[✘$count ](bold red)"
conflicted = "[⚡$count ](bold red)"

[nodejs]
symbol = "󰎙 "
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

[python]
symbol = "󱔎 "
format = '[$symbol($virtualenv )](bold yellow)'

[docker_context]
symbol = "󰡨 "
format = "[$symbol$context](bold blue) "
only_with_files = true

[cmd_duration]
min_time = 3000
format = " [$duration](bold yellow) "

[status]
disabled = false
format = "[$status ](bold red)"
recognize_signal_code = true
pipestatus = false

[character]
success_symbol = "[❯](green)"
error_symbol = "[❯](red)"
vimcmd_symbol = "[❮](blue)"
format = "$symbol "
STARSHIP_EOF

  mkdir -p "$HOME/.config"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if cmp -s "$tmp" "$dest" 2>/dev/null; then
      log "$dest already up to date"
      rm -f "$tmp"
      return 0
    fi
    mv "$dest" "${dest}.bak.${TS}"
    log "Backed up existing $dest -> ${dest}.bak.${TS}"
  fi
  mv "$tmp" "$dest"
  chmod 644 "$dest"
  log "Installed $dest"
}

# ---------------------------------------------------------------------------
# nano -> vi wrapper
#   /usr/local/bin precedes /usr/bin in PATH on all major distros, so this
#   shadows the real nano (the real package is left untouched).
# ---------------------------------------------------------------------------
install_nano_wrapper() {
  local dest="/usr/local/bin/nano" tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<'EOF'
#!/bin/sh
# nano -> vi wrapper (installed by install.sh)
if command -v vi >/dev/null 2>&1; then
  exec vi "$@"
else
  exec vim "$@"
fi
EOF

  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    log "nano wrapper already up to date"
  elif $SUDO mkdir -p /usr/local/bin && $SUDO install -m 0755 "$tmp" "$dest"; then
    log "Installed $dest -> vi"
  else
    warn "Could not write $dest (need root?)"
  fi
  rm -f "$tmp"

  hash -r 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# ~/.bashrc wiring (must run AFTER the .bashrc dotfile step, which replaces it)
# ---------------------------------------------------------------------------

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

# Add the starship init only if .bashrc doesn't initialise it already.
ensure_starship_init() {
  local rc="$HOME/.bashrc"
  have starship || { warn "starship binary not found; skipping prompt init"; return 0; }
  [ -f "$rc" ] || touch "$rc"

  if grep -q 'starship init bash' "$rc"; then
    log "starship init already present in $rc"
    return 0
  fi

  cat >> "$rc" <<'EOF'

# >>> starship >>>
if [[ $- == *i* ]] && command -v starship >/dev/null 2>&1; then
  eval "$(starship init bash)"
fi
# <<< starship <<<
EOF
  log "Added starship init to $rc"
}

# ---------------------------------------------------------------------------
# 1. Core packages: tmux, vim
# ---------------------------------------------------------------------------
log "Installing tmux and vim..."
for p in tmux vim; do
  if have "$p"; then
    log "$p already installed"
  else
    pkg_install "$p" || warn "Failed to install $p via $PM"
  fi
done

# ---------------------------------------------------------------------------
# 1b. nano -> vi (after vim is installed, so the wrapper has a target)
# ---------------------------------------------------------------------------
log "Replacing nano with vi..."
install_nano_wrapper

# ---------------------------------------------------------------------------
# 2. Dotfiles
# ---------------------------------------------------------------------------
log "Installing dotfiles..."
install_dotfile "$TMUX_CONF_URL" "$HOME/.tmux.conf"
install_dotfile "$VIMRC_URL"     "$HOME/.vimrc"
install_dotfile "$BASHRC_URL"    "$HOME/.bashrc"

# ---------------------------------------------------------------------------
# 3. CLI toolset: xclip, fzf, fd, ripgrep, sesh, starship
# ---------------------------------------------------------------------------
log "Installing CLI toolset..."

# xclip (package manager only; needs an X server anyway)
if have xclip; then
  log "xclip already installed"
else
  pkg_install xclip || warn "Could not install xclip"
fi

# fzf
if have fzf; then
  log "fzf already installed"
else
  if ! pkg_install fzf; then
    warn "Package install of fzf failed; trying GitHub release..."
    if [ -n "$ARCH_GO" ]; then
      gh_install "junegunn/fzf" "linux_${ARCH_GO}\.tar\.gz$" "fzf" \
        || warn "Could not install fzf"
    fi
  fi
fi

# fd (Debian/Ubuntu ship it as 'fdfind')
if have fd; then
  log "fd already installed"
else
  case "$PM" in
    apt|dnf|yum) FD_PKG="fd-find" ;;
    *)           FD_PKG="fd" ;;
  esac
  if ! pkg_install "$FD_PKG"; then
    warn "Package install of fd failed; trying GitHub release..."
    if [ -n "$ARCH_RUST" ]; then
      gh_install "sharkdp/fd" "${ARCH_RUST}-unknown-linux-musl\.tar\.gz$" "fd" \
        || warn "Could not install fd"
    fi
  fi
  if ! have fd && have fdfind; then
    mkdir -p "$HOME/.local/bin"
    ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
    log "Linked fdfind -> ~/.local/bin/fd"
  fi
fi

# ripgrep
if have rg; then
  log "ripgrep already installed"
else
  if ! pkg_install ripgrep; then
    warn "Package install of ripgrep failed; trying GitHub release..."
    if [ "$ARCH_RUST" = "x86_64" ]; then
      gh_install "BurntSushi/ripgrep" "x86_64-unknown-linux-musl\.tar\.gz$" "rg" \
        || warn "Could not install ripgrep"
    elif [ "$ARCH_RUST" = "aarch64" ]; then
      gh_install "BurntSushi/ripgrep" "aarch64-unknown-linux-gnu\.tar\.gz$" "rg" \
        || warn "Could not install ripgrep"
    fi
  fi
fi

# sesh (not in distro repos; GitHub release binary)
if have sesh; then
  log "sesh already installed"
else
  if [ -n "$ARCH_SESH" ]; then
    gh_install "joshmedeski/sesh" "Linux_${ARCH_SESH}\.tar\.gz$" "sesh" \
      || warn "Could not install sesh"
  else
    warn "Unsupported architecture for sesh: $(uname -m)"
  fi
fi

# starship: package manager -> GitHub release -> official installer
if have starship; then
  log "starship already installed"
else
  if ! pkg_install starship; then
    warn "Package install of starship failed; trying GitHub release..."
    if [ -n "$ARCH_RUST" ]; then
      gh_install "starship/starship" "${ARCH_RUST}-unknown-linux-musl\.tar\.gz$" "starship" \
        || warn "GitHub release failed for starship"
    fi
  fi
  if ! have starship; then
    warn "Trying the official starship installer..."
    mkdir -p "$HOME/.local/bin"
    fetch_stdout "https://starship.rs/install.sh" \
      | sh -s -- -y -b "$HOME/.local/bin" </dev/null \
      || warn "Could not install starship"
  fi
fi

# starship config (~/.config/starship.toml)
log "Installing starship config..."
install_starship_config

# Wire up ~/.bashrc (after the .bashrc dotfile step; both are idempotent)
ensure_local_bin_path
ensure_starship_init

# ---------------------------------------------------------------------------
# 4. Verify
# ---------------------------------------------------------------------------
verify() {
  log "Verification:"
  local t
  for t in tmux vim xclip fzf fd rg sesh starship; do
    if have "$t"; then
      printf '    \033[1;32m✓\033[0m %-8s %s\n' "$t" "$(command -v "$t")"
    else
      printf '    \033[1;31m✗\033[0m %-8s not found\n' "$t"
    fi
  done
  if [ -x /usr/local/bin/nano ]; then
    printf '    \033[1;32m✓\033[0m %-8s %s (wrapper to vi)\n' "nano" "$(command -v nano)"
  else
    printf '    \033[1;31m✗\033[0m %-8s wrapper not installed\n' "nano"
  fi
  if [ -f "$HOME/.config/starship.toml" ]; then
    printf '    \033[1;32m✓\033[0m %-8s %s\n' "config" "$HOME/.config/starship.toml"
  else
    printf '    \033[1;31m✗\033[0m %-8s starship.toml not found\n' "config"
  fi
  if grep -q 'starship init bash' "$HOME/.bashrc" 2>/dev/null; then
    printf '    \033[1;32m✓\033[0m %-8s starship init found in ~/.bashrc\n' "bashrc"
  else
    printf '    \033[1;31m✗\033[0m %-8s no starship init in ~/.bashrc\n' "bashrc"
  fi
  if grep -qE 'PATH=.*\.local/bin' "$HOME/.bashrc" 2>/dev/null; then
    printf '    \033[1;32m✓\033[0m %-8s ~/.local/bin PATH export in ~/.bashrc\n' "bashrc"
  else
    printf '    \033[1;31m✗\033[0m %-8s no ~/.local/bin PATH export in ~/.bashrc\n' "bashrc"
  fi
}
verify

log "Done. Start a new shell or run: source ~/.bashrc"
