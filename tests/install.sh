#!/bin/sh
# Exercise both invocation paths without network access or a user manager.
set -eu
umask 077
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" TMPDIR="$work/tmp" FIXTURES="$work"
export PATH="$work/bin:$HOME/.local/bin:$PATH"
mkdir -p "$HOME" "$TMPDIR" "$work/bin" "$work/package"

cat > "$work/bin/systemctl" <<'SH'
#!/bin/sh
case "$*" in
    "--user show-environment")
        if [ -n "${MANAGER_RUNTIME:-}" ]; then
            printf '%s\n' "${XDG_RUNTIME_DIR:-unset}" >> "$FIXTURES/probes"
            [ "${XDG_RUNTIME_DIR:-}" = "$MANAGER_RUNTIME" ] || exit 1
        fi
        exit 0 ;;
    "--user show tailscaled.service -p FragmentPath --value")
        case "${XDG_CONFIG_HOME:-}" in
            /*) base=$XDG_CONFIG_HOME ;;
            *) base="$HOME/.config" ;;
        esac
        echo "${MANAGER_CONFIG:-$base}/systemd/user/tailscaled.service" ;;
    "is-active --quiet tailscaled.service") exit 3 ;;
    *)
        if [ -n "${MANAGER_RUNTIME:-}" ]; then
            [ "${XDG_RUNTIME_DIR:-}" = "$MANAGER_RUNTIME" ] || exit 1
        fi
        echo "$*" >> "$FIXTURES/service-actions" ;;
esac
SH
cat > "$work/bin/curl" <<'SH'
#!/bin/sh
set -eu
# curl -fsSL URL -o PATH
case "$2" in
    */tailscale_*.tgz.sha256) sha256sum "$FIXTURES/package.tgz" > "$4" ;;
    */tailscale_*.tgz) cp "$FIXTURES/package.tgz" "$4" ;;
    */"${EXPECTED_REF:-main}"/*)
        path=${2#*/"${EXPECTED_REF:-main}"/}
        echo "$path" >> "$FIXTURES/downloads"
        if [ "$path" = "${FAIL_DOWNLOAD:-}" ]; then
            echo partial > "$4"
            exit 1
        fi
        cp "$path" "$4"
        ;;
    *) exit 1 ;;
esac
SH
printf '#!/bin/sh\nexit 0\n' > "$work/bin/loginctl"
chmod +x "$work"/bin/*
export TAILSCALE_VERSION=1.2.3

package() {
    echo "$1" > "$work/package/tailscale"
    echo "$1" > "$work/package/tailscaled"
    tar -czf "$work/package.tgz" -C "$work" package
}

package old
sh ./install.sh
test "$(readlink "$HOME/.local/bin/tailscaled")" = ../share/tailscale/tailscaled
chmod 0644 "$HOME/.config/tailscale/tailscaled.defaults"
echo custom > "$HOME/.config/tailscale/tailscaled.defaults"
echo state > "$HOME/.local/state/tailscale/tailscaled.state"
echo local > "$HOME/.config/systemd/user/tailscaled.service"
cp -a "$HOME" "$work/before"
: > "$work/service-actions"

package new
if FAIL_DOWNLOAD=systemd/tailscale-online.target sh < install.sh 2>"$work/error"; then
    echo "installer succeeded with an incomplete download" >&2
    exit 1
fi
grep -q 'failed to download systemd/tailscale-online.target' "$work/error"
diff -r "$work/before" "$HOME"
test ! -s "$work/service-actions"
test -z "$(ls -A "$TMPDIR")"

sh < install.sh
test "$(cat "$HOME/.local/bin/tailscaled")" = new
test "$(cat "$HOME/.local/share/tailscale/tailscale")" = new
test "$(cat "$HOME/.config/tailscale/tailscaled.defaults")" = custom
test "$(cat "$HOME/.local/state/tailscale/tailscaled.state")" = state
test "$(stat -c %a "$HOME/.config/tailscale/tailscaled.defaults")" = 644
cmp systemd/tailscaled.service "$HOME/.config/systemd/user/tailscaled.service"
cmp bin/tailscale "$HOME/.local/bin/tailscale"
grep -qx -- '--user restart tailscaled.service' "$work/service-actions"

expect_failure() {
    if "$@" >"$work/out" 2>"$work/error"; then
        echo "unexpected success: $*" >&2
        exit 1
    fi
    test -s "$work/error"
}

# Changing only the shell environment must not silently replace the node.
: > "$work/service-actions"
expect_failure env XDG_STATE_HOME="$work/fresh" sh ./install.sh
grep -q 'existing state' "$work/error"
mkdir -p "$work/fresh/tailscale"
expect_failure env XDG_STATE_HOME="$work/fresh" sh ./install.sh
grep -q 'existing state' "$work/error"
expect_failure env XDG_CONFIG_HOME="$work/fresh" sh ./install.sh
grep -q 'existing defaults' "$work/error"
expect_failure env MANAGER_CONFIG="$work/wrong" sh ./install.sh
grep -q XDG_CONFIG_HOME "$work/error"
if grep -q restart "$work/service-actions"; then exit 1; fi

# A fresh installation under non-default XDG roots, including spaces.
export HOME="$work/other home"
export XDG_CONFIG_HOME="$work/custom config" XDG_DATA_HOME="$work/custom data"
export XDG_STATE_HOME="$work/custom state & %H | \$HOME" XDG_RUNTIME_DIR="$work/run"
mkdir "$HOME" "$XDG_RUNTIME_DIR"
export PATH="$work/bin:$HOME/.local/bin:$PATH"
(umask 000; sh < install.sh)
for dir in "$XDG_CONFIG_HOME/tailscale" "$XDG_DATA_HOME/tailscale" "$XDG_STATE_HOME/tailscale"; do
    test "$(stat -c %a "$dir")" = 700
done
defaults="$XDG_CONFIG_HOME/tailscale/tailscaled.defaults"
test "$(stat -c %a "$defaults")" = 600
test ! -e "$HOME/.config"
test ! -e "$HOME/.local/share"
test ! -e "$HOME/.local/state"
test "$(readlink -f "$HOME/.local/bin/tailscaled")" = "$XDG_DATA_HOME/tailscale/tailscaled"
unit="$XDG_CONFIG_HOME/systemd/user/tailscaled.service"
grep -Fqx "Environment=\"TS_LOGS_DIR=$work/custom state & %%H | \$HOME/tailscale\"" "$unit"
grep -Fq "\"--statedir=$work/custom state & %%H | \$\$HOME/tailscale\"" "$unit"

cat > "$XDG_DATA_HOME/tailscale/tailscale" <<'SHIM'
#!/bin/sh
printf '%s\n' "$@"
SHIM
# Substitute a private stand-in for /run/user so tests never see a real daemon.
standard="$work/run-user/$(id -u)"
mkdir -p "$standard/tailscale" "$XDG_RUNTIME_DIR/tailscale"
cli="$work/cli"
sed "s|/run/user/|$work/run-user/|g" "$HOME/.local/bin/tailscale" > "$cli"
chmod +x "$cli"
sed "s|/run/user/|$work/run-user/|g" install.sh > "$work/portal-install.sh"

check_socket() {
    "$cli" status "two words" > "$work/args"
    printf '%s\n' "--socket=$1/tailscale/tailscaled.sock" status "two words" | cmp - "$work/args"
}

# A missing daemon or a regular file must not switch the selected path.
check_socket "$XDG_RUNTIME_DIR"
chmod 0755 "$XDG_RUNTIME_DIR"
expect_failure "$cli" status
expect_failure env XDG_RUNTIME_DIR=relative "$cli" status
chmod 0700 "$XDG_RUNTIME_DIR"
touch "$standard/tailscale/tailscaled.sock"
check_socket "$XDG_RUNTIME_DIR"
rm "$standard/tailscale/tailscaled.sock"
bind_socket() {
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1/tailscale/tailscaled.sock"
}
bind_socket "$standard"
check_socket "$standard"
(unset XDG_RUNTIME_DIR; check_socket "$standard")
chmod 0755 "$standard"
expect_failure "$cli" status
expect_failure env MANAGER_RUNTIME="$standard" sh "$work/portal-install.sh"
grep -q 'private runtime directory' "$work/error"
chmod 0700 "$standard"
bind_socket "$XDG_RUNTIME_DIR"
check_socket "$XDG_RUNTIME_DIR"

# A portal session retries once. Later systemctl calls must use the same path.
: > "$work/probes"
MANAGER_RUNTIME="$standard" sh "$work/portal-install.sh"
printf '%s\n' "$XDG_RUNTIME_DIR" "$standard" | cmp - "$work/probes"
: > "$work/probes"
MANAGER_RUNTIME="$XDG_RUNTIME_DIR" sh "$work/portal-install.sh"
printf '%s\n' "$XDG_RUNTIME_DIR" | cmp - "$work/probes"
: > "$work/service-actions"
expect_failure env MANAGER_RUNTIME="$work/missing" sh "$work/portal-install.sh"
grep -q 'systemd user manager is unavailable' "$work/error"
test ! -s "$work/service-actions"

# Preserve a user-managed defaults symlink and its target permissions.
mv "$defaults" "$work/original"
chmod 0644 "$work/original"
ln -s "$work/original" "$defaults"
sh ./install.sh
test -L "$defaults"
test "$(stat -c %a "$work/original")" = 644

# Refuse to chmod a symlink target before replacing binaries or restarting.
: > "$work/service-actions"
package newer
mkdir "$work/target"
chmod 0755 "$work/target"
mv "$XDG_STATE_HOME/tailscale" "$work/old-state"
ln -s "$work/target" "$XDG_STATE_HOME/tailscale"
expect_failure sh ./install.sh
grep -q 'symlink state directory' "$work/error"
test "$(stat -c %a "$work/target")" = 755
test "$(cat "$HOME/.local/bin/tailscaled")" = new
test ! -s "$work/service-actions"

# Relative XDG paths are ignored, as required by the base directory spec.
export HOME="$work/relative"
export PATH="$work/bin:$HOME/.local/bin:$PATH"
mkdir "$HOME"
export XDG_DATA_HOME=relative XDG_STATE_HOME=relative XDG_CONFIG_HOME=relative
sh ./install.sh
test -d "$HOME/.local/state/tailscale"
test -f "$HOME/.local/share/tailscale/tailscaled"
test -f "$HOME/.config/tailscale/tailscaled.defaults"

# Emulate existing shared-home layouts on old and new user managers.
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME
for profile in setgid group-private group-shared; do
    export HOME="$work/$profile"
    export PATH="$work/bin:$HOME/.local/bin:$PATH"
    dropin="$HOME/.config/systemd/user/tailscaled.service.d/shared-home.conf"
    state="$HOME/.local/state/tailscale"
    mkdir -p "$HOME/.local/bin" "$HOME/.local/share/tailscale" "$state/master" \
        "$HOME/.config/tailscale" "$(dirname "$dropin")"
    chmod 0775 "$HOME/.local" "$HOME/.local/bin" "$HOME/.local/share" \
        "$HOME/.local/share/tailscale" "$HOME/.config" "$HOME/.config/tailscale" \
        "$HOME/.config/systemd" "$HOME/.config/systemd/user"
    case "$profile" in
        setgid) chmod 2775 "$HOME/.config"; chmod 2755 "$HOME/.local" ;;
        group-private) chmod 0700 "$HOME/.config" ;;
    esac
    echo state > "$state/master/tailscaled.state"
    printf '%s\n' '[Service]' 'Environment=TS_LOGS_DIR=%h/.local/state/tailscale/%H' > "$dropin"
    cp "$dropin" "$work/dropin"
    modes() {
        stat -c %a "$HOME/.local" "$HOME/.local/bin" "$HOME/.local/share/tailscale" \
            "$HOME/.config" "$HOME/.config/tailscale" "$HOME/.config/systemd/user"
    }
    before=$(modes)
    (umask 002; sh ./install.sh) 2>"$work/messages"
    test ! -s "$work/messages"
    test "$before" = "$(modes)"
    test "$(stat -c %a "$state")" = 700
    test "$(cat "$state/master/tailscaled.state")" = state
    cmp "$dropin" "$work/dropin"
    unit="$HOME/.config/systemd/user/tailscaled.service"
    grep -Fq -- '--statedir=%h/.local/state/tailscale' "$unit"
    grep -Fq 'TS_LOGS_DIR=%h/.local/state/tailscale' "$unit"
done

# Both release entry points must fetch files at the exact commit, even
# when the downloaded script is saved alongside another local checkout.
sh .github/scripts/build-release.sh "$work/release"
(cd "$work/release" && sha256sum -c install.sh.sha256)
export EXPECTED_REF
EXPECTED_REF=$(git rev-parse HEAD)
mkdir "$work/release/systemd"
echo unrelated > "$work/release/systemd/tailscaled.service"
for invocation in file stdin; do
    export HOME="$work/release-$invocation"
    export PATH="$work/bin:$HOME/.local/bin:$PATH"
    mkdir "$HOME"
    : > "$work/downloads"
    if [ "$invocation" = file ]; then
        sh "$work/release/install.sh"
    else
        sh < "$work/release/install.sh"
    fi
    test "$(wc -l < "$work/downloads")" -eq 5
    cmp systemd/tailscaled.service "$HOME/.config/systemd/user/tailscaled.service"
done
