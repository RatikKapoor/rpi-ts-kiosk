# rpi-kiosk

A reproducible Raspberry Pi 5 image that boots straight into a fullscreen
Chromium kiosk on a page served over Tailscale — no desktop, no login prompt,
no first-boot wizard.

Boot chain:

```
power on ──► Wi-Fi (WPA2) ──► tailscale up ──► sway (bare compositor) ──► Chromium
                                                                        │
                        local splash page on 127.0.0.1:8099 ◄──────────┘
                                    │  probes link / clock / tailnet / target
                                    └─► redirects itself to KIOSK_URL when the target answers
```

The splash page is why a slow boot looks like progress instead of a black
screen, and why a broken tailnet says "Tailscale · needslogin" instead of
leaving you guessing.

## Requirements

- Raspberry Pi 5 (arm64 image), an SD card, HDMI display
- Docker Desktop running (the build runs in a Debian container)
- ~20 GB free disk, 45–70 min for a cold build, ~15 min thereafter
- macOS or Linux host

## Quickstart

```bash
make setup            # fetches pi-gen (submodule), creates .env, checks Docker
$EDITOR .env          # Wi-Fi, Tailscale auth key, target URL, SSH public key
make image            # builds pi-gen/deploy/*.img.xz
make verify           # mounts the image and asserts the provisioning
make flash DEVICE=/dev/rdiskN     # diskutil list to find the device
```

`.env` holds secrets and is gitignored. Everything it controls is documented in
[.env.example](.env.example); the ones that matter most:

| Variable | Meaning |
|---|---|
| `TARGET_HOSTNAME` | device hostname and default tailnet name |
| `WIFI_1_SSID` / `WIFI_1_PSK` | first choice network (`WIFI_2_*`, ..., up to 8) |
| `WIFI_<n>_COUNTRY` | optional per-network regulatory domain override |
| `WPA_COUNTRY` | the radio's boot-time regulatory domain |
| `TS_AUTHKEY` | Tailscale auth key (reusable, non-ephemeral, ideally `tag:kiosk`) |
| `KIOSK_URL` | page to display once the tailnet is up |
| `SSH_PUBKEY` | your public key; SSH is key-only, and only reachable via the tailnet |
| `KIOSK_NIGHTLY_RESTART` | daily browser restart, local time (default `04:00`) |
| `ROOTFS_READONLY` | `1` = overlayfs root via `overlayroot` (resets the profile each boot) |

## What the image contains

| Path | Purpose |
|---|---|
| `/etc/kiosk/kiosk.env` | tunables: Chromium flags, probe cadence, monitor mode |
| `/etc/kiosk/site.env` | generated: `KIOSK_URL`, tailnet hostname, schedule |
| `/usr/local/bin/kiosk-session` | launches `sway` + Chromium |
| `/etc/kiosk/sway.conf` | compositor config (no bar, no borders, black background) |
| `/usr/local/bin/kiosk-splash.py` | local status/redirect server |
| `/usr/local/share/kiosk/logo.png` | splash icon, white line art on transparent |
| `/usr/local/bin/kiosk-tailscale-up` | idempotent `tailscale up` with retries |
| `/usr/local/bin/kiosk-watchdog` | restarts a wedged browser |
| `/usr/local/bin/kiosk-tv` | HDMI-CEC: wake the TV / select this input / standby / power state |
| `/usr/local/bin/kiosk-cec` | turns TV-remote buttons into key presses and menu actions |
| `/usr/local/bin/kiosk-cdp` | drives the browser on screen (navigate, reload, eval) |
| `/usr/local/share/kiosk/menu.html` | on-screen menu: resume, reload, restart kiosk, reboot, power off |
| `/etc/sudoers.d/kiosk-menu` | exactly three privileged commands for that menu (0440) |
| `/usr/local/bin/kiosk-health-log` | boot / clean-shutdown / undervoltage record (`/var/lib/kiosk/health.log`) |
| `/etc/NetworkManager/system-connections/rpi-kiosk-wifi-<n>.nmconnection` | Wi-Fi profiles, lowest number wins (0600) |
| `/etc/NetworkManager/dispatcher.d/50-kiosk-regdom` | applies a per-network regulatory domain |
| `/etc/tailscale/authkey` | auth key (0600, root) |

Units: `kiosk.service`, `kiosk-splash.service`, `kiosk-tailscale-up.service`,
`kiosk-watchdog.timer`, `kiosk-nightly.timer`, `seatd.service`, `tailscaled.service`.

## Design notes

- **Several Wi-Fi networks, in priority order.** Each `WIFI_<n>_*` triple
  becomes its own NetworkManager profile with `autoconnect-priority=100-n`, so
  the first listed network wins when both are in range and NetworkManager falls
  through to the next one if activation fails.
- **One radio, one regulatory domain.** `WPA_COUNTRY` sets
  `cfg80211.ieee80211_regdom` on the kernel command line at boot, which is what
  the radio is calibrated for where the device lives. Setting
  `WIFI_<n>_COUNTRY` adds a NetworkManager dispatcher hook that calls
  `iw reg set <code>` when that specific network connects — same radio, so it
  applies globally while connected (a vendor driver may ignore it; it then just
  logs and continues).
- **`sway`, not a desktop.** sway runs as a bare compositor (no bar, no
  borders, no reachable window management) with Chromium as its only client.
  `seatd` gives it the DRM device without a PAM session, so the kiosk is a plain
  system service — no getty autologin, no `graphical.target`. Chromium is a
  *sibling* of the compositor, so the systemd unit's lifetime tracks the
  browser: if Chromium dies, the session ends and restarts.
- **The pointer hides itself.** `seat seat0 hide_cursor <KIOSK_CURSOR_HIDE_MS>`
  hides the cursor after 1.5 s without movement and shows it again on the next
  movement. This is the reason for sway over cage, which can only hide the
  pointer permanently (via a transparent cursor theme). `KIOSK_CURSOR_HIDE_MS=0`
  keeps it visible; `KIOSK_OUTPUT_MODE=1920x1080` pins the video mode.
- **Chromium starts *before* the tailnet is up.** It is pointed at the splash
  server, which polls and redirects. Waiting for the network before painting
  was the alternative; it costs 20-40 s of black screen.
- **DNS is pinned.** NetworkManager runs with `dns=none` and `tailscaled` with
  `--accept-dns=false`; `/etc/resolv.conf` points at `100.100.100.100` (served
  locally by tailscaled, so it works before the internet is up) with
  `KIOSK_FALLBACK_DNS` behind it. Set `TS_ACCEPT_DNS=true` to hand DNS back to
  tailscaled instead.
- **The clock matters, and is gated on.** A Pi has no RTC, so at boot the
  clock is minutes-to-hours stale. The splash refuses to redirect until
  systemd-timesyncd reports a trusted clock (`/run/systemd/timesync/synchronized`),
  because the corrective NTP jump makes tailscaled rebind the tailnet path and
  kills any WebRTC connection that was established moments earlier — which looks
  exactly like the page crashing and reloading. After a 90 s grace period the
  page opens anyway, so a network without NTP still shows the kiosk.
- **The kiosk splash page is the boot screen.** `disable_splash=1`,
  `logo.nologo` and `quiet` keep the firmware, kernel logo and console text off
  the screen, so the first thing visible is the splash page with the frog and
  the four boot checks. `kiosk.service` does not wait for the network before
  starting, because the page only needs localhost until it polls the target.
- **The splash logo is generated, not hand-drawn.** `scripts/gen-logo.sh <source.png>`
  converts artwork into white line art on transparency (dark strokes become
  white, everything else transparent) at the size the splash page uses.
  Credentials in `KIOSK_URL` query parameters (`pwd`, `token`, ...) are masked
  on the splash page, which anyone standing in front of the kiosk can read.
- **CEC is done in userspace.** The kernel is supposed to turn CEC UI commands
  into key events, but it drops them on this platform even with every
  prerequisite in place (`Allow RC Passthrough` set, `rc0: protocols=[cec]`,
  `rc-cec` keymap registered, the right input device). `kiosk-cec` therefore
  reads the CEC traffic itself (`cec-ctl --wait-for-msgs`, the unprivileged
  follower path) and synthesises key presses with `wtype`. Presses stay open
  until their `RELEASED` arrives, so the repeat `PRESSED` messages a TV sends on
  a slightly longer tap do not move the menu twice.
- **Failure recovery.** `kiosk.service` is `Restart=always`; a watchdog timer
  restarts the browser after 3 bad checks; a nightly restart bounds leaks;
  `RuntimeWatchdogSec=60` reboots a hung board if the SoC watchdog is present.

## Operating it

SSH (over the tailnet only):

```bash
ssh admin@<TARGET_HOSTNAME>           # key-only auth
sudo journalctl -u kiosk -u kiosk-splash -f
```

Control the television (works over SSH):

```bash
ssh admin@froggy-kiosk kiosk-tv on        # wake the TV and switch it to this input
ssh admin@froggy-kiosk kiosk-tv status    # ask the TV for its power state
ssh admin@froggy-kiosk kiosk-tv standby   # put the TV into standby
```

The TV remote drives the kiosk: arrows/OK/digits/media keys are forwarded to the
page, and the menu-ish buttons (`root menu`, `setup menu`, `contents menu`,
`display information`, `exit`) open an on-screen menu with *Resume stream*,
*Wake the TV*, *Reload the page*, *Restart the kiosk*, *Reboot* and *Power off*.
The same actions are reachable from anywhere on the tailnet:

```bash
curl -X POST http://froggy-kiosk:8099/api/menu/reload      # also: tv-on, restart-kiosk, reboot, poweroff
```

Change the displayed page without rebuilding:

```bash
sudo sed -i "s|^KIOSK_URL=.*|KIOSK_URL='https://new.target/'|" /etc/kiosk/site.env
sudo systemctl restart kiosk-splash kiosk
```

Local recovery, if the kiosk is not on the tailnet: plug in a keyboard and use
`Ctrl+Alt+F2` for a text console (`admin` login).

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Splash stops at "Wi-Fi" | wrong SSID/passphrase, or the AP uses a channel the boot regulatory domain does not allow — check `nmcli device`, `iw reg get`, and `journalctl -u NetworkManager` |
| "Tailscale · needslogin" | auth key expired or revoked; check key expiry in the admin console (`tailscale up --auth-key=...`) |
| "Target page: TLS/certificate error" | the clock check above it should be red; wait for NTP or fix `TIMEZONE_DEFAULT` |
| "Target page: unreachable" | tailnet ACLs do not allow this node to reach the target, or MagicDNS is disabled |
| Chromium exits immediately, journal says "No usable sandbox" | append `--no-sandbox` to `KIOSK_CHROMIUM_FLAGS` in `/etc/kiosk/kiosk.env` and restart (user namespaces may be disabled by a custom `cmdline.txt`) |
| Black screen, no splash | `journalctl -u kiosk -b`; usually the DRM/seat setup — confirm `seatd` is running and `id kiosk` includes `video` |
| Chromium exits with SIGABRT / `Failed to get the path for 1001` | `/var/lib/kiosk` is not owned by `kiosk`, so it cannot write its profile or crash database |
| GPU process restart loop (`gl=none,angle=none not found`) | remove `--use-gl=egl` from `KIOSK_CHROMIUM_FLAGS`; Chromium 156 only accepts ANGLE backends |
| Page reloads itself a few seconds after boot | the NTP clock jump (see above); fixed by the clock gate, `grep -i "time jump" /var/log/syslog`-style check: `journalctl -u tailscaled -b \| grep time-jump` |
| Did the board reset itself? | `sudo cat /var/lib/kiosk/health.log` — `previous_shutdown=unclean` means watchdog reset or power loss, not a browser problem |
| TV remote does nothing | `sudo cec-ctl -d /dev/cec0 --logical-addresses` should show `Allow RC Passthrough`; set `KIOSK_CEC_DEBUG=1` in `kiosk.env` to log every raw CEC message |
| Menu jumps two items per press | the TV is repeating `PRESSED`; raise the debounce in `kiosk-cec` (`DEBOUNCE_S`) |
| Page too small / fills a quarter of a 4K TV | `KIOSK_DEVICE_SCALE_FACTOR=2` for readability; keep `KIOSK_OUTPUT_SCALE=1`, Chromium ignores wl_output scale and a compositor scale pins the page to a corner |
| Cursor never disappears | `KIOSK_CURSOR_HIDE_MS` is `0`/empty, or the pointer device keeps reporting motion |
| No icon on the splash page | `/usr/local/share/kiosk/logo.png` is missing; `curl -I 127.0.0.1:8099/logo.png` should return 200 |
| Video stutters | drop `--enable-features=VaapiVideoDecoder` from `KIOSK_CHROMIUM_FLAGS` |

## Repository layout

```
Makefile                 build / verify / flash entry points
scripts/gen-config.sh    .env -> pi-gen/config + stage-kiosk/files (validates hard)
scripts/verify-image.sh  loop-mounts the image and asserts its contents
stage-kiosk/             the custom pi-gen stage
  overlay/               files copied verbatim into the rootfs
  templates/             files rendered at build time
  files/                 generated from .env (gitignored: contains secrets)
pi-gen/                  RPi-Distro/pi-gen, arm64 branch, pinned as a submodule
```

## Development

Conventional Commits, SemVer tags:

```bash
git commit -m "fix(kiosk): keep sway on tty1 when a keyboard is present"
make release NEW_VERSION=0.2.0 && git push --follow-tags
```

`make image` copies `stage-kiosk/` into the pi-gen tree, so editing a stage
script does not require a clean build — pi-gen reuses `pi-gen/work` and rebuilds
from the cached rootfs in a few minutes.
