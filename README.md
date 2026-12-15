# Video Kiosk

A fullscreen video kiosk for Raspberry Pi. Auto-plays and rotates through a list of
YouTube live streams or videos using `mpv`, with smooth transitions and no black frames.

For how it all works internally, see [ARCHITECTURE.md](ARCHITECTURE.md).

## Install

On a fresh Raspberry Pi OS Bookworm install with network configured:

```bash
git clone https://github.com/yodalf/kiosk.git
cd kiosk
./kiosk-setup.sh     # do NOT run as root
sudo reboot
```

The setup installs dependencies, copies scripts to `$HOME`, enables the systemd
service, and sets up autologin on tty1. It is safe to re-run.

It also installs two things `apt` does not provide in a usable version: the
official `yt-dlp` build and the `deno` JavaScript runtime it needs for YouTube,
both in `/usr/local/bin`. Keep them current with:

```bash
sudo kiosk-extras-update            # download, test, install; reverts if the player fails
sudo kiosk-extras-update --check    # report only
```

Other displays can show the same stream as the kiosk: a small read-only
service answers with the URL that is playing right now (status 503 while
nothing plays).

```bash
curl http://<kiosk address>:8765/
```

## Configure

Edit the playlist:

```bash
nano ~/kiosk.url
```

URL file format:

```
# 5                                  ← optional: rotation interval in minutes (default 1)
https://www.youtube.com/live/xxxxx   ← one URL per line
https://www.youtube.com/live/yyyyy
# comment lines and blank lines are ignored
```

Changes take effect within a few seconds — no restart needed.

The kiosk plays video only (no audio).

**Dead URLs retire themselves.** When a URL fails to load and YouTube says the
video is gone (not merely offline, and not a bot challenge), and the next URL
then plays, it gets one strike — at most one per day. After 3 strikes it is
moved from `~/kiosk.url` to `~/kiosk.url.removed`, with the date, the reason
and the last title seen. A URL that plays again is forgiven.

The same goes for streams that only replay recordings under a "HIGHLIGHTS"
banner: one strike a day when the kiosk skips them for it, forgiven by one
full showing without the banner, retired after 3 strikes. To bring a URL
back, copy its line from `kiosk.url.removed` into `kiosk.url`.

To switch between bundled playlists (`nature.url`, `world.url`, …):

```bash
rm ~/kiosk.url
ln -s ~/nature.url ~/kiosk.url
```

The running kiosk picks up the new playlist within a few seconds — no restart
needed.

## Manage

```bash
sudo systemctl restart kiosk.service    # restart
systemctl status kiosk.service          # check status
tail -f /tmp/kiosk.log                  # live logs
sudo journalctl -u kiosk.service -f     # system logs
```

## Troubleshoot

- **Won't start after boot** — `systemctl status kiosk.service` and
  `sudo journalctl -u kiosk.service -n 50`.
- **Videos won't play** — check network, confirm `mpv` and `yt-dlp` are installed,
  validate the URLs manually with `yt-dlp <url>`. If every URL fails with
  "Sign in to confirm you're not a bot", YouTube is challenging your IP
  address; it usually lifts within the hour. The kiosk backs off by itself
  (`grep "backing off" /tmp/kiosk.log`) and resumes when a stream loads.
- **Videos stopped after a yt-dlp update** — `sudo kiosk-extras-update` tests a
  new build before installing it; if you updated by hand, the previous binary
  is `/usr/local/bin/yt-dlp.prev`.
- **Black screen / display issues** — inspect `~/.local/share/xorg/Xorg.0.log`
  for `EE` / `WW` lines.
- **Pi drops off the network** — the Wi-Fi watchdog bounces the link after
  3 bad minutes and reboots after 6. See what it did with
  `journalctl -t wifi-watchdog`.

## License

Provided as-is for personal and commercial use.

## Credits

Built with [mpv](https://mpv.io/), [yt-dlp](https://github.com/yt-dlp/yt-dlp),
and [socat](http://www.dest-unreach.org/socat/).
