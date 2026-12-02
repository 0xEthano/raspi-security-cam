# Raspberry Pi 5 Networked Security Camera

A hardened home security camera application built around a Raspberry Pi 5, a USB UVC-compliant webcam, and Raspberry Pi OS Lite (64-bit, Debian 13 "trixie"), run headless.

This is a Raspberry Pi 5 port of [0xEthano/bbb-security-cam](https://github.com/0xEthano/bbb-security-cam), which targets the BeagleBone Black. See [What changed from the BeagleBone version](#what-changed-from-the-beaglebone-version).

It provides:

- 720p live camera streaming @ 15fps
- Motion-triggered recording: by default six minutes before and at least six minutes after each trigger (adjustable)
- A RAM ring buffer: continuous recording never touches the disk; only motion events are written
- Saved events on a dedicated drive (USB SSD/flash drive or NVMe) or a size-capped area of the boot microSD
- Remote administration over WireGuard, SSH restricted to WireGuard VPN peers
- nftables firewalling / [fail2ban](https://github.com/fail2ban/fail2ban) setup
- systemd-managed camera and recording services
- Auto saved event pruning and storage limits

The project was designed to run on limited resources, so video processing is avoided whenever possible. A Pi 5 has far more headroom than the original board, but the same low-overhead design keeps it cool and leaves the MJPG frames untouched.

For installation and initial configuration, see the project's setup guide.

**---**

## Hardware

Developed with:

- Raspberry Pi 5 (any RAM size) with a microSD card for the OS
- A USB UVC webcam (the original project used a Microsoft LifeCam Cinema)
- Somewhere to keep saved events: a USB SSD/flash drive or NVMe, or a fixed-size image file on the boot microSD (see the guide, step 5). Because the ring buffer is in RAM, the microSD only takes writes when motion is detected.
- Ethernet (recommended) or Wi-Fi
- The official 27 W USB-C power supply. With a 5 V / 3 A supply the Pi 5 limits its USB ports to 600 mA in total, which a webcam plus a USB drive can exceed. Phone chargers and PC USB-C ports cause under-voltage (`vcgencmd get_throttled` not `0x0`), which throttles the Pi and risks SD card corruption and webcam dropouts.

Not supported: Raspberry Pi Camera Modules on the CSI connectors. On a Pi 5 those are only reachable through libcamera, and the Motion package in Debian does not speak libcamera. Use a USB webcam.

Camera configuration:

- Resolution: `1280x720`
- Frame rate: `15 FPS`
- Camera format: hardware MJPG

The OS and application stack run from the boot microSD. The rolling buffer lives in RAM, and only motion events are written to the recording filesystem.

**---**

## Software

This setup uses:

- [Raspberry Pi OS Lite (64-bit)](https://www.raspberrypi.com/software/operating-systems/), Debian 13 "trixie" based
- [Motion](https://motion-project.github.io/)
- [FFmpeg](https://ffmpeg.org/download.html)
- [WireGuard](https://www.wireguard.com/install/)
- [OpenSSH](https://www.openssh.org/)
- [nftables](https://wiki.nftables.org/wiki-nftables/index.php/Main_Page)
- [fail2ban](https://github.com/fail2ban/fail2ban)

**---**

# Architecture

The camera device is owned by Motion, which handles the video stream and motion detection.
A separate FFmpeg process reads Motion's local MJPG stream and maintains a rolling collection of 30-second video segments in RAM.
When Motion detects activity, the event collector copies the recent pre-trigger segments to disk and keeps copying new segments for at least six minutes after the event trigger.

Saved events are stored under:

```text
/var/lib/security-cam/saved_events/
```

The rolling buffer is stored in RAM, on a tmpfs:

```text
/run/security-cam/ring/
```

It holds about 14 segments. At 720p15 a real scene gives about 15 MB per segment, so roughly 225 MB of RAM (a simple, static scene uses less). The RAM disk is capped at 384 MB by default; change the cap with `--ring-ram=SIZE` when running the installer. Idle recording therefore writes nothing to the SD card or drive. The ring writer refuses to start if `/run/security-cam` is not a tmpfs, so it can never fall back to disk. The buffer is lost on reboot, which is fine: it only ever holds the last few minutes.

`/var/lib/security-cam` must be a separate mounted filesystem (a drive, or a size-capped image file on the microSD), so saved events can never fill up the OS. Events are not saved if nothing is mounted there; the live stream and RAM buffer keep running.

With the default lengths each saved event is 25 segments, about 375 MB at 720p15. See [Storage Retention](#storage-retention) to shorten events.

**---**

# Security Model

The system is configured with a default-deny firewall. External access is intended to occur only through WireGuard.

Because a headless Pi has no easy console to fall back on, the installer leaves SSH open to the LAN (key-only) until a WireGuard peer has actually connected, and closes it when you re-run it with `--lockdown`. See the setup guide.

The default VPN addresses are:

```text
Pi:             10.10.10.1
Computer 1:     10.10.10.2
Computer 2:     10.10.10.3
Computer 3:     10.10.10.4
```

Additional peers can be configured as needed.
SSH and the live camera stream are restricted to authenticated WireGuard peers.
The Motion control interface remains localhost-only.

**---**

# Camera Control

The main camera control utility is:

```bash
sudo /usr/local/sbin/security-cam-ctl {status|on|off|restart}
```

`status` reports the state of the segment-ring and Motion services and how much RAM the ring buffer is using.

`off` stops the camera/recording services.

`on` brings the camera system back online.

`restart` runs `off` then `on`.

**---**

# Check Storage

Check free space on the recording drive:
```bash
df -h /var/lib/security-cam
```

Inspect saved-event and rolling-buffer usage:
```bash
sudo du -sh /var/lib/security-cam/saved_events
df -h /run/security-cam      # ring buffer, in RAM
```

Confirm that the recording filesystem is actually mounted:
```bash
findmnt /var/lib/security-cam
```

**---**

# Export Saved Events to a PC

The event files are owned by the restricted `motion` account. To export them, stop camera activity and create an archive directly on the recording drive:
```bash
sudo /usr/local/sbin/security-cam-ctl off
```

```bash
sudo tar -cf /var/lib/security-cam/saved_events.tar \
  -C /var/lib/security-cam saved_events
```

MJPG video is already compressed, so an uncompressed `.tar` avoids unnecessary CPU usage.

Make the archive accessible to the normal SSH user:
```bash
sudo chown "$USER": /var/lib/security-cam/saved_events.tar
sudo chmod 600 /var/lib/security-cam/saved_events.tar
sudo chmod 751 /var/lib/security-cam
```

From Windows PowerShell:
```powershell
scp pi-cam:/var/lib/security-cam/saved_events.tar "$env:USERPROFILE\Videos\"
```

After confirming the transfer:
```bash
sudo rm -f /var/lib/security-cam/saved_events.tar
sudo chmod 750 /var/lib/security-cam
sudo /usr/local/sbin/security-cam-ctl on
```

**---**

# Clearing Saved Events

If no event is being saved (`pgrep -af save-event` prints nothing), you can skip straight to the `find` command below. Otherwise, stop the services that can write to the recording drive first:
```bash
sudo systemctl stop segment-ring.service motion.service prune-saved-events.timer
```

Confirm that nothing is actively writing:
```bash
sudo fuser -vm /var/lib/security-cam/saved_events
```

A kernel mount entry for `/var/lib/security-cam` is normal.

Remove all saved events while preserving the directory itself:
```bash
sudo find /var/lib/security-cam/saved_events \
  -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
```

And the created saved_events.tar if present:
```bash
sudo rm -f /var/lib/security-cam/saved_events.tar
```

Restore ownership and permissions:
```bash
sudo chown motion:motion /var/lib/security-cam/saved_events
```

```bash
sudo chmod 750 \
  /var/lib/security-cam/saved_events \
  /var/lib/security-cam
```

Restart recording (only needed if you stopped the services above):
```bash
sudo systemctl start motion.service
sudo systemctl start segment-ring.service
sudo systemctl start prune-saved-events.timer
```

**---**

# Storage Retention

Saved-event retention is configured through:
```text
/etc/security-cam/storage.conf
```

Default:
```text
MAX_EVENT_GIB=8
MAX_EVENT_AGE_DAYS=14
MIN_FREE_GIB=2
PRE_ROLL_SEGMENTS=12
POST_TRIGGER_SEGMENTS=13
```

The pruning service periodically removes old recordings according to the first three limits.

The last two set the length of each saved event in 30-second segments: how much video from before the trigger is kept (0–12), and how much from the trigger onwards (1–60). The defaults keep six minutes before and at least six after, about 25 segments per event. At 720p15 a real scene produces about 15 MB per segment, so that's roughly 375 MB per event. For example, `PRE_ROLL_SEGMENTS=4` and `POST_TRIGGER_SEGMENTS=7` keep two minutes before and three after, about 165 MB. Changes apply to the next event; no restart is needed. If motion keeps happening, an event is extended so it still covers `POST_TRIGGER_SEGMENTS` after the latest trigger.

**---**

# Important Paths

```text
*Configuration:
/etc/motion/motion.conf
/etc/nftables.conf
/etc/security-cam/storage.conf
/etc/wireguard/wg0.conf

*Project:
/opt/security-cam/

*Camera control:
/usr/local/sbin/security-cam-ctl

*Video storage:
/run/security-cam/ring/              (RAM)
/var/lib/security-cam/saved_events/  (disk)
```

**---**

# Design Goals

The project prioritizes:

1. Low CPU usage
2. No disk writes while idle; the rolling buffer stays in RAM
3. Automatic recording to disk only when motion is detected
4. Secure, hardened remote access
5. No publicly exposed camera or SSH interfaces
6. Automatic recovery after reboot
7. Service isolation using systemd
8. Simple maintenance through standard/builtin Linux utilities

# What changed from the BeagleBone version

- **Admin account.** Nothing assumes a `debian` user. The installer uses the account that ran `sudo` (the one created in Raspberry Pi Imager) for `AllowUsers` and the sudoers rule, or `--admin-user=NAME`.
- **No lockout on a headless board.** The BBB has a USB serial console to recover with; a Pi 5 does not. SSH from the LAN stays open until WireGuard has a handshake, then `--lockdown` closes it.
- **SSH hardening that actually wins.** The sshd drop-in is installed as `01-security-cam.conf`. Raspberry Pi OS provisions with cloud-init, whose `50-cloud-init.conf` can set `PasswordAuthentication yes` and would override the original `90-` file. The installer also checks the effective settings with `sshd -T`.
- **Camera device.** A Pi 5 has many `/dev/video*` nodes of its own, so the installer points Motion at the webcam's stable `/dev/v4l/by-id/...` path instead of assuming `/dev/video0`.
- **RAM ring buffer.** The BBB had only 512 MB of RAM, so its ring buffer lived on the uSD. With 2 GB or more on the Pi, the ring sits on a tmpfs and only event footage is written, which saves wear on the microSD. Event segments are now copied (the old hard links cannot cross from RAM to disk), and event state lives in RAM too, so a power cut mid-event can no longer leave a stale "event in progress" that blocks the next one.
- **Storage.** Saved events go to a USB/NVMe drive, or to a fixed-size image file on the boot microSD.
- **Motion service.** A systemd drop-in creates `/run/motion` and restarts Motion on failure, and the installer restarts Motion so the new config replaces the package default.
- **True 30-second segments.** Motion's stream has no timestamps, so FFmpeg assumed 25 fps and each "30-second" segment actually spanned 50 seconds at 15 fps (and played back fast). The ring writer now timestamps frames by arrival time, so segments, pre-roll and the six-minute post-trigger window match what this README describes.
- **No gap before the trigger.** The original saved the pre-roll up to, but not including, the last segment finished before the trigger, and started post-trigger collection after it, so the 30 seconds just before every trigger were lost. Saved events are now continuous, and the pre-roll and post-trigger lengths are settings in `storage.conf`.
- **Fixes carried along.** The prune timer's unit no longer fails when no event is active, sudoers/nftables are validated before they are installed, and re-running the installer keeps `storage.conf` and backs up `motion.conf`.

**---**

# Block Diagram

Diagram of the original BeagleBone project. On the Pi the ring buffer is in RAM and event segments are copied rather than hard-linked; otherwise the flow is the same. Created by gitdiagram.com.

[![Architecture diagram of 0xethano/bbb-security-cam](https://gitdiagram.com/0xethano/bbb-security-cam/diagram.png)](https://gitdiagram.com/0xethano/bbb-security-cam?utm_source=readme&utm_medium=picture)