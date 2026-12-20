# Update Tailscale User Setup

Update Tailscale User Setup by running the installer again. The installer replaces the managed Tailscale binaries and setup files while preserving the user configuration and Tailscale node state.

Tailscale User Setup does not maintain its own version manager or versioned installation tree.

## Update to the latest stable version

Run the installer again:

```sh
curl -fsSL https://github.com/daylight-00/tailscale-user-setup/releases/latest/download/install.sh | sh
```

The installer verifies the stable binary archive and stages the setup files before replacing any installed files. If a download fails, the existing installation stays in place. After a successful update, the installer restarts the user daemon.

Check the installed Tailscale version:

```sh
tailscale version
```

## Pin a setup release

The default command updates both the setup and the upstream binaries. Follow [Pin the setup version](install.md#pin-the-setup-version) to select them independently. To update only the setup, specify your current upstream version with `TAILSCALE_VERSION`.

## Update to a specific Tailscale version

Set `TAILSCALE_VERSION` to select an upstream Tailscale version explicitly:

```sh
curl -fsSL https://github.com/daylight-00/tailscale-user-setup/releases/latest/download/install.sh \
  | TAILSCALE_VERSION=1.102.3 sh
```

The same mechanism can be used to install an older version if you need to roll back the Tailscale binary payload.

## Update from the unstable track

To install the latest upstream unstable build:

```sh
curl -fsSL https://github.com/daylight-00/tailscale-user-setup/releases/latest/download/install.sh \
  | TRACK=unstable sh
```

To return to the stable track, run the installer again without `TRACK=unstable`.

For information about upstream release tracks, refer to [Install unstable Tailscale clients](https://tailscale.com/docs/install/unstable).

## Changing XDG paths

Keep the same login environment for updates. Older installations used fixed paths even when XDG variables were set. The installer stops if it finds the default state directory or defaults file and its new destination is missing. It does not move or merge files.

Before switching paths, stop and disable the old service on all affected hosts. Move its state and configuration securely to the new locations, including any unit drop-ins. Keep a single active copy of each node identity. Update older shared-home drop-ins to use the [current paths](install.md#use-a-shared-home-directory). Set the new paths for the shell and user manager, then rerun the installer. Verify the node identity before removing obsolete files.

## What the installer updates

Paths below show the [XDG defaults](user-setup.md#xdg-aligned-paths).

The installer manages these files:

```text
~/.local/share/tailscale/tailscale
~/.local/share/tailscale/tailscaled
~/.local/bin/tailscale
~/.local/bin/tailscaled
~/.config/systemd/user/tailscaled.service
~/.config/systemd/user/tailscale-wait-online.service
~/.config/systemd/user/tailscale-online.target
```

The `tailscaled` command is a symbolic link to the managed daemon binary.

The installer preserves an existing user configuration file:

```text
~/.config/tailscale/tailscaled.defaults
```

It also preserves the daemon state under:

```text
~/.local/state/tailscale
```

As a result, updating the setup does not intentionally create a new Tailscale node identity.

If you use the [shared-home configuration](install.md#use-a-shared-home-directory), the installer preserves its systemd drop-in. The binaries and base units are shared across the participating hosts, but the installer restarts only the host where it runs. After installing or updating the shared files, reload and restart the user service on each other active host:

```sh
systemctl --user daemon-reload
systemctl --user restart tailscaled.service
```

The shared-home drop-in overrides `ExecStart`. If the base service command changes in a future Tailscale User Setup release, update the drop-in from the current installation guide.

## About `tailscale update`

Tailscale User Setup uses its own installer as the supported update path. Use the commands in this document instead of relying on `tailscale update` to manage this per-user filesystem layout and systemd user service.

The `tailscale update` command remains part of the upstream Tailscale CLI; refer to [Install Tailscale](https://tailscale.com/docs/install) for upstream update options.

## Related topics

- [Install Tailscale as a user](install.md)
- [Uninstall Tailscale User Setup](uninstall.md)
- [Tailscale User Setup on Linux](user-setup.md)
