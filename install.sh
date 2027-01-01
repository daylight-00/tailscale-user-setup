#!/bin/sh
# Install Tailscale User Setup for the current Linux user.
#
# Environment variables:
#   TRACK=stable|unstable           Tailscale release track (default: stable)
#   TAILSCALE_VERSION=1.102.3       Pin the upstream Tailscale version

set -eu
umask 077

REPO="daylight-00/tailscale-user-setup"
TRACK="${TRACK:-stable}"
TAILSCALE_VERSION="${TAILSCALE_VERSION:-}"
SETUP_REF=main
RAW_BASE="https://raw.githubusercontent.com/$REPO/$SETUP_REF"
PKGS_BASE="https://pkgs.tailscale.com/$TRACK"

say() {
    printf '%s\n' "$*"
}

warn() {
    printf 'warning: %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

fetch() {
    url=$1
    output=$2

    if [ "$DOWNLOADER" = curl ]; then
        curl -fsSL "$url" -o "$output"
    else
        wget -q -O "$output" "$url"
    fi
}

cleanup() {
    if [ -n "${TEMP_FILE:-}" ]; then
        rm -f "$TEMP_FILE"
    fi
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
    if [ -n "${STAGE_DIR:-}" ] && [ -d "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}

# XDG base directories must be absolute. Ignore relative values.
xdg_path() {
    case "$1" in
        /*) printf '%s\n' "$1" | sed 's:/\{1,\}$::' ;;
        *) printf '%s\n' "$2" ;;
    esac
}

init_paths() {
    DATA_DIR=$(xdg_path "${XDG_DATA_HOME:-}" "$HOME/.local/share")/tailscale
    BIN_DIR="$HOME/.local/bin"
    STATE_DIR=$(xdg_path "${XDG_STATE_HOME:-}" "$HOME/.local/state")/tailscale
    config_home=$(xdg_path "${XDG_CONFIG_HOME:-}" "$HOME/.config")
    CONFIG_DIR="$config_home/tailscale"
    UNIT_DIR="$config_home/systemd/user"
    DEFAULTS_FILE="$CONFIG_DIR/tailscaled.defaults"

    # Never silently start a fresh node or discard settings on an XDG upgrade.
    old_state="$HOME/.local/state/tailscale"
    if [ "$STATE_DIR" != "$old_state" ] && [ -d "$old_state" ]; then
        if [ ! -d "$STATE_DIR" ] ||
            { [ -f "$old_state/tailscaled.state" ] && [ ! -f "$STATE_DIR/tailscaled.state" ]; }; then
            die "existing state in $old_state; migrate it before changing XDG_STATE_HOME"
        fi
    fi
    if [ "$config_home" != "$HOME/.config" ] &&
        [ -f "$HOME/.config/tailscale/tailscaled.defaults" ] && [ ! -f "$DEFAULTS_FILE" ]; then
        die "migrate the existing defaults before changing XDG_CONFIG_HOME"
    fi
}

prepare_directories() {
    # Respect existing shared paths. Only the node state needs a forced mode.
    mkdir -p "$BIN_DIR" "$UNIT_DIR"
    # Only the leaf directories belong to this setup.
    # shellcheck disable=SC2174
    mkdir -p -m 0700 "$DATA_DIR" "$CONFIG_DIR" "$STATE_DIR"
    [ ! -L "$STATE_DIR" ] || die "refusing symlink state directory: $STATE_DIR"
    chmod 0700 "$STATE_DIR"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)          ARCH=amd64 ;;
        i386|i486|i586|i686)   ARCH=386 ;;
        aarch64|arm64)         ARCH=arm64 ;;
        arm|armv5*|armv6*|armv7*|armv8l)
                               ARCH=arm ;;
        mips)                  ARCH=mips ;;
        mipsel|mipsle)         ARCH=mipsle ;;
        mips64)                ARCH=mips64 ;;
        mips64el|mips64le)     ARCH=mips64le ;;
        riscv64)               ARCH=riscv64 ;;
        *) die "unsupported architecture: $(uname -m)" ;;
    esac
}

check_environment() {
    [ "$(uname -s)" = Linux ] || die "this installer supports Linux only"
    [ -n "${HOME:-}" ] || die "HOME is not set"
    [ -d "$HOME" ] || die "HOME does not exist: $HOME"
    case "$HOME" in /*) ;; *) die "HOME must be absolute" ;; esac
    uid=$(id -u)
    [ "$uid" -ne 0 ] || die "run this installer as a regular user, not root"

    case "$TRACK" in
        stable|unstable) ;;
        *) die "unsupported TRACK: $TRACK" ;;
    esac

    # Portal shells can point XDG_RUNTIME_DIR at a job-specific scratch path.
    if ! systemctl --user show-environment >/dev/null 2>&1; then
        runtime_dir="/run/user/$uid"
        [ "${XDG_RUNTIME_DIR:-}" != "$runtime_dir" ] ||
            die "systemd user manager is unavailable"
        if [ ! -d "$runtime_dir" ] || [ "$(stat -Lc %u:%a "$runtime_dir")" != "$uid:700" ]; then
            die "systemd user manager is unavailable and no private runtime directory exists at $runtime_dir"
        fi
        export XDG_RUNTIME_DIR="$runtime_dir"
        systemctl --user show-environment >/dev/null 2>&1 ||
            die "systemd user manager is unavailable even with XDG_RUNTIME_DIR=$runtime_dir"
    fi
}

warn_system_daemon() {
    if systemctl is-active --quiet tailscaled.service 2>/dev/null; then
        warn "system tailscaled.service is active; continuing with a separate per-user daemon"
    fi
}

find_local_repo() {
    LOCAL_REPO=""
    # Release assets always use their own revision, even inside a checkout.
    [ "$SETUP_REF" = main ] || return 0

    case "$0" in
        */*)
            if script_dir=$(
                CDPATH=
                cd -- "$(dirname -- "$0")" 2>/dev/null || exit 1
                pwd
            ); then
                :
            else
                script_dir=""
            fi
            if [ -n "$script_dir" ] &&
               [ -f "$script_dir/systemd/tailscaled.service" ]; then
                LOCAL_REPO=$script_dir
            fi
            ;;
    esac
}

stage_project_file() {
    source_path=$1
    staged="$TMP_DIR/setup/$source_path"
    mkdir -p "$(dirname "$staged")"

    if [ -n "$LOCAL_REPO" ]; then
        cp "$LOCAL_REPO/$source_path" "$staged"
    else
        fetch "$RAW_BASE/$source_path" "$staged" ||
            die "failed to download $source_path from $REPO"
    fi
    [ -s "$staged" ] || die "empty setup file: $source_path"
}

# Older user managers expand %S to the configuration directory. Keep the
# default unit portable and render custom state paths only in the staged copy.
configure_state_path() {
    [ "$STATE_DIR" != "$HOME/.local/state/tailscale" ] || return 0
    unit="$TMP_DIR/setup/systemd/tailscaled.service"
    case "$STATE_DIR" in
        *[[:cntrl:]]*) die "control characters in XDG_STATE_HOME" ;;
    esac
    # Escape unit quotes and specifiers, then sed replacement metacharacters.
    path=$(printf '%s\n' "$STATE_DIR" | sed 's/["\\]/\\&/g; s/%/%%/g; s/[\\&|]/\\&/g')
    # Only ExecStart performs dollar expansion.
    arg=$(printf '%s\n' "$path" | sed 's/\$/$$/g')
    sed -e "/^Environment=/s|%h/.local/state/tailscale|$path|" \
        -e "/--statedir=/s|%h/.local/state/tailscale|$arg|" "$unit" > "$unit.new"
    mv "$unit.new" "$unit"
}

install_project_file() {
    source_path=$1
    destination=$2
    mode=$3
    TEMP_FILE=$(mktemp "$destination.tmp.XXXXXXXXXX")
    cp "$TMP_DIR/setup/$source_path" "$TEMP_FILE"
    chmod "$mode" "$TEMP_FILE"
    mv -T "$TEMP_FILE" "$destination"
    TEMP_FILE=""
}

resolve_version() {
    if [ -n "$TAILSCALE_VERSION" ]; then
        VERSION=$TAILSCALE_VERSION
        return
    fi

    latest_json="$TMP_DIR/latest.json"
    fetch "$PKGS_BASE/?mode=json&os=linux" "$latest_json" ||
        die "failed to resolve the latest Tailscale $TRACK release"

    VERSION=$(
        tr -d '\n\r' < "$latest_json" |
            sed -n 's/.*"TarballsVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'
    )

    [ -n "$VERSION" ] ||
        die "could not parse the latest Tailscale tarball version"
}

download_tailscale() {
    TARBALL="tailscale_${VERSION}_${ARCH}.tgz"
    ARCHIVE="$TMP_DIR/$TARBALL"
    CHECKSUM="$TMP_DIR/$TARBALL.sha256"

    say "Downloading Tailscale $VERSION ($ARCH)..."

    fetch "$PKGS_BASE/$TARBALL" "$ARCHIVE" ||
        die "failed to download $TARBALL"
    fetch "$PKGS_BASE/$TARBALL.sha256" "$CHECKSUM" ||
        die "failed to download checksum for $TARBALL"

    expected=$(sed -n '1{s/[[:space:]].*$//;p;}' "$CHECKSUM")
    actual=$(sha256sum "$ARCHIVE" | sed 's/[[:space:]].*$//')

    [ "${#expected}" -eq 64 ] || die "invalid SHA-256 response for $TARBALL"
    [ "$actual" = "$expected" ] || die "checksum verification failed for $TARBALL"
}

install_binaries() {
    extract_dir="$TMP_DIR/extract"
    mkdir -p "$extract_dir"
    tar -xzf "$ARCHIVE" --strip-components=1 -C "$extract_dir"

    [ -f "$extract_dir/tailscale" ] || die "archive does not contain tailscale"
    [ -f "$extract_dir/tailscaled" ] || die "archive does not contain tailscaled"

    if [ -L "$extract_dir/tailscale" ] || [ -L "$extract_dir/tailscaled" ]; then
        die "expected regular binaries in the archive"
    fi
    prepare_directories
    STAGE_DIR=$(mktemp -d "$DATA_DIR/.install.XXXXXXXXXX")

    cp "$extract_dir/tailscale" "$STAGE_DIR/tailscale"
    cp "$extract_dir/tailscaled" "$STAGE_DIR/tailscaled"
    chmod 0755 "$STAGE_DIR/tailscale" "$STAGE_DIR/tailscaled"

    mv -T "$STAGE_DIR/tailscale" "$DATA_DIR/tailscale"
    mv -T "$STAGE_DIR/tailscaled" "$DATA_DIR/tailscaled"
    rmdir "$STAGE_DIR"
    STAGE_DIR=""
}

setup_files() {
    # Use the same file list for staging and installation.
    "$1" bin/tailscale "$BIN_DIR/tailscale" 0755
    if [ ! -e "$DEFAULTS_FILE" ] && [ ! -L "$DEFAULTS_FILE" ]; then
        "$1" systemd/tailscaled.defaults "$DEFAULTS_FILE" 0600
    fi
    "$1" systemd/tailscaled.service "$UNIT_DIR/tailscaled.service" 0644
    "$1" systemd/tailscale-wait-online.service "$UNIT_DIR/tailscale-wait-online.service" 0644
    "$1" systemd/tailscale-online.target "$UNIT_DIR/tailscale-online.target" 0644
}

install_setup_files() {
    if [ -e "$DEFAULTS_FILE" ]; then
        say "Preserving existing $DEFAULTS_FILE"
    fi
    setup_files install_project_file
    target="$DATA_DIR/tailscaled"
    if [ "$DATA_DIR" = "$HOME/.local/share/tailscale" ]; then
        target=../share/tailscale/tailscaled
    fi
    ln -sfT "$target" "$BIN_DIR/tailscaled"
}

check_path() {
    TAILSCALE_ON_PATH=0
    resolved=$(command -v tailscale 2>/dev/null || true)

    if [ "$resolved" = "$BIN_DIR/tailscale" ]; then
        TAILSCALE_ON_PATH=1
        return
    fi

    case ":${PATH:-}:" in
        *:"$BIN_DIR":*) ;;
        *) warn "$BIN_DIR is not on PATH; add it before using tailscale" ;;
    esac

    if [ -n "$resolved" ]; then
        warn "tailscale currently resolves to $resolved instead of $BIN_DIR/tailscale"
    fi
}

check_linger() {
    LINGER_HINT=0

    command -v loginctl >/dev/null 2>&1 || return 0

    linger=$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)
    if [ "$linger" = no ]; then
        LINGER_HINT=1
    fi
}

usage() {
    cat <<'USAGE'
Tailscale User Setup installer

Installs the official Tailscale static binaries as a per-user Linux service.

Environment variables:
  XDG_DATA_HOME, XDG_CONFIG_HOME, XDG_STATE_HOME
      Absolute base directories. Use the same paths in the systemd user manager.

  TRACK=stable|unstable
      Tailscale release track. Default: stable.

  TAILSCALE_VERSION=1.102.3
      Install a specific Tailscale version instead of the latest release.
USAGE
}

main() {
    case "${1:-}" in
        -h|--help)
            usage
            exit 0
            ;;
        "") ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac

    need_cmd uname
    need_cmd id
    need_cmd stat
    need_cmd systemctl
    need_cmd mkdir
    need_cmd dirname
    need_cmd mktemp
    need_cmd rm
    need_cmd cp
    need_cmd mv
    need_cmd chmod
    need_cmd ln
    need_cmd sed
    need_cmd tr
    need_cmd tar
    need_cmd sha256sum

    if command -v curl >/dev/null 2>&1; then
        DOWNLOADER=curl
    elif command -v wget >/dev/null 2>&1; then
        DOWNLOADER=wget
    else
        die "either curl or wget is required"
    fi

    check_environment
    init_paths
    detect_arch
    warn_system_daemon
    find_local_repo

    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tailscale-user-setup.XXXXXXXXXX")
    STAGE_DIR=""
    TEMP_FILE=""
    trap cleanup 0
    trap 'exit 1' HUP INT TERM

    resolve_version
    case "$VERSION" in
        *[!a-zA-Z0-9.+-]*) die "invalid Tailscale version: $VERSION" ;;
    esac
    download_tailscale
    # A failed setup download must leave the running installation intact.
    setup_files stage_project_file
    configure_state_path
    install_binaries
    install_setup_files

    systemctl --user daemon-reload
    # The manager may have been started with different XDG settings.
    loaded=$(systemctl --user show tailscaled.service -p FragmentPath --value)
    [ "$loaded" = "$UNIT_DIR/tailscaled.service" ] ||
        die "systemd did not load $UNIT_DIR/tailscaled.service; check XDG_CONFIG_HOME"
    systemctl --user enable --quiet tailscaled.service
    systemctl --user restart tailscaled.service ||
        die "tailscaled.service failed; inspect it with: journalctl --user -u tailscaled.service"

    check_path
    check_linger

    cleanup
    TMP_DIR=""
    trap - 0 HUP INT TERM

    if [ "$LINGER_HINT" = 1 ]; then
        say ""
        # shellcheck disable=SC2016
        say 'Tip: run `loginctl enable-linger "$(id -un)"` to keep Tailscale running after logout.'
    fi

    say ""
    if [ "$TAILSCALE_ON_PATH" = 1 ]; then
        say "Installation complete! Log in to start using Tailscale by running:"
        say ""
        say "tailscale up"
    else
        say "Installation complete!"
    fi
}

# Keep execution at the bottom so a truncated curl | sh download cannot execute
# a partially downloaded installer.
main "$@"
