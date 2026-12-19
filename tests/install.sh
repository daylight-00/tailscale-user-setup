#!/bin/sh
# Exercise both invocation paths without network access or a user manager.
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" TMPDIR="$work/tmp" FIXTURES="$work"
export PATH="$work/bin:$HOME/.local/bin:$PATH"
mkdir -p "$HOME" "$TMPDIR" "$work/bin" "$work/package"

cat > "$work/bin/systemctl" <<'SH'
#!/bin/sh
case "$*" in
    "--user show-environment") exit 0 ;;
    "is-active --quiet tailscaled.service") exit 3 ;;
    *) echo "$*" >> "$FIXTURES/service-actions" ;;
esac
SH
cat > "$work/bin/curl" <<'SH'
#!/bin/sh
set -eu
# curl -fsSL URL -o PATH
case "$2" in
    */tailscale_*.tgz.sha256) sha256sum "$FIXTURES/package.tgz" > "$4" ;;
    */tailscale_*.tgz) cp "$FIXTURES/package.tgz" "$4" ;;
    */main/*)
        path=${2#*/main/}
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
cmp systemd/tailscaled.service "$HOME/.config/systemd/user/tailscaled.service"
cmp bin/tailscale "$HOME/.local/bin/tailscale"
grep -qx -- '--user restart tailscaled.service' "$work/service-actions"
