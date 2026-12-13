# DriveLens

Unprivileged USB/removable drive safe-eject, NVMe/SATA thermal monitor, and network mounts cockpit for the [Omarchy](https://omarchy.org) desktop shell.

![DriveLens preview](preview.png)

## Features

- **Removable & USB Drives (`Removable` tab, `v1.2.0`):** Instant block-device hotplug via `udevadm monitor`, negotiated USB link-speed badges (`10 Gbps`, `5 Gbps`, `480 Mbps`) with an automatic amber warning whenever a USB 3 drive falls back to USB 2 speed, live `/proc/diskstats` read/write throughput badges (so you see when a copy has finished flushing before ejecting), partition usage bars, 1-click Mount / File Manager / Terminal (`xdg-terminal-exec`), fast 3-second polling while open, and action-bound 2-click safe eject (`udisksctl unmount` + `udisksctl power-off`) with optional `desktopNotifications`.
- **Internal Drives & Thermals (`Internal` tab):** Lists internal NVMe and SATA drives with live hardware temperatures read directly from Linux sysfs `hwmon`, live R/W throughput, and mounted partition usage bars.
- **Network Mounts (`Network` tab):** Reads active SMB/CIFS, NFS, SSHFS, rclone, and DAVFS mounts from `/proc/self/mountinfo` with 1-click File Manager and Terminal launch.
- **Selectable bar indicator:** Compact monochrome icon by default (turns accent when USB drives are attached, warning/urgent on hot drives), or toggle the inline `Icon` / `Pill` switcher in the header to show USB count or max NVMe temperature in the bar.
- **7 built-in languages:** English, Danish, German, Spanish, French, Japanese, and Brazilian Portuguese.

## Security & Privacy

- **100% local & unprivileged:** DriveLens requires zero elevated privileges and makes zero network requests. Removable drive mount/eject actions use desktop `udisksctl --no-user-interaction`.
- **Fail-closed safety guards:** Every mount or eject re-queries `lsblk -J` live and fails closed if `lsblk` fails, if the device path does not match the strict `/dev/` block-device allowlist, if the device is not removable/hotplug/USB, or if any partition holds a protected system mountpoint (`/`, `/boot`, `/home`, `/var`, `/usr`, `/etc`, `/nix`, swap).
- **Action-bound 2-click eject confirmation:** Eject confirmations are strictly bound to `eject:/dev/<disk>`, display the exact drive being confirmed, and clear automatically whenever the removable drive list updates.
- **Bounded subprocesses:** All helper subprocess calls use streaming `selectors` with per-stream byte caps and monotonic wall-clock deadlines.

## Configuration

| Setting | Default | Description |
| --- | --- | --- |
| `barDisplay` | `icon` | `icon` (compact icon) or `pill` (USB count or max temp). Also toggleable inside the panel header. |
| `refreshIntervalSec` | `15` | Block device & temperature poll interval in seconds (`5`–`120`). |
| `warnTempC` | `55` | Amber warning temperature threshold in °C (`40`–`80`). |
| `critTempC` | `68` | Urgent critical temperature threshold in °C (`50`–`95`). |

## Requirements

- `python3` (standard library only, no third-party packages)
- `lsblk` (from `util-linux`)
- Optional: `udisksctl` (for unprivileged removable mount/eject), `udevadm` (instant USB hotplug detection), `xdg-open` (for opening mountpoints)

## Installation & Removal

Install from the Omarchy Plugin Marketplace (or clone into `~/.config/omarchy/plugins/io.github.yanntalhouarne.drive-lens` and add `io.github.yanntalhouarne.drive-lens` to your Omarchy bar):

```bash
omarchy plugin install io.github.yanntalhouarne.drive-lens
```

To remove DriveLens, uninstall via Omarchy and restart the shell:

```bash
omarchy plugin remove io.github.yanntalhouarne.drive-lens
```

## License

MIT — see [LICENSE](LICENSE).
