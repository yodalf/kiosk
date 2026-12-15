# Architecture

This document explains how the kiosk works, starting from the 10,000-foot view
and drilling down into the runtime internals of `kiosk.sh`.

## 1. The big picture

The kiosk is one shell script (`kiosk.sh`) driving one media player (`mpv`), wrapped
by systemd so it starts on boot and restarts on failure.

```
┌─────────────────────────────────────────────────────────────┐
│  boot → systemd → X server → kiosk.sh → mpv → HDMI display  │
└─────────────────────────────────────────────────────────────┘
```

- A **playlist** (`~/kiosk.url`) lists the URLs to show.
- `kiosk.sh` picks URLs in shuffled order and tells `mpv` which one to play next.
- `mpv` streams the URL full-screen. Transitions are seamless because `mpv` stays
  alive between videos — it never exits, it just loads a new file.
- When the playlist file changes on disk, `kiosk.sh` notices and re-shuffles.
- An optional OCR pass ("highlight monitor") periodically screenshots the video
  and skips to the next URL if a skip pattern (e.g. `HIGHLIGHT` or
  `Stream currently offline`) appears on screen.
- URLs are resolved by `yt-dlp` (called by `mpv`). When nothing loads the
  script **backs off** instead of hammering YouTube, and URLs that are gone
  for good are **retired** from the playlist after three days.

## 2. Boot flow

```
  power on
     │
     ▼
  systemd boots
     │
     ▼
  getty@tty1 disabled, kiosk.service starts         ← kiosk.service
     │
     ▼
  kiosk-with-x.sh runs on vt1                       ← wrapper with hardcoded $USER
     │
     ▼
  startx /home/<user>/kiosk.sh -- :0 vt1            ← X server starts
     │
     ▼
  kiosk.sh runs as the X session's only program
     │
     ▼
  kiosk.sh launches mpv in IPC mode and enters main loop
```

A few notes on this chain:

- **`kiosk.service`** is the systemd unit. It uses `Conflicts=getty@tty1.service`
  so the login prompt doesn't fight for tty1, and `Restart=always` so a crash
  recovers automatically (`always`, not `on-failure`, because `startx` exits 0
  even when `kiosk.sh` fails). On a fresh boot, 2–3 restart attempts before X
  wins exclusive VT1 control are normal. See `kiosk.service` in the repo.
- **`kiosk-with-x.sh`** exists because `startx` must be invoked by a real user,
  not as root. The setup script substitutes `USERNAME` and installs it in
  `$HOME` so systemd can `ExecStart` it directly.
- **`kiosk-monitor.service`** is a separate watchdog (installed but disabled by
  default) that kicks `getty@tty1` if the X process dies — a belt-and-suspenders
  backup for `kiosk.service`'s own `Restart=always`.
- **`wifi-watchdog.timer`** runs `wifi-watchdog.sh` every minute as root. The
  Pi is on Wi-Fi and the link has failed in two ways: the access point
  refusing association, and the brcmfmac firmware silently ceasing to receive
  broadcasts (the Pi keeps streaming but nobody on the LAN can reach it). The
  script checks NetworkManager state, pings the gateway, and sniffs for other
  hosts' ARP/mDNS broadcasts for up to 40 s. Three consecutive failures bounce
  the connection (and tailscaled); six trigger a reboot, guarded by a 10 min
  minimum uptime and one reboot per hour. `journalctl -t wifi-watchdog` shows
  its history.

## 3. Components

| File | Role |
|------|------|
| `kiosk.sh` | The runtime. Spawns mpv, manages rotation, monitors state. |
| `kiosk-setup.sh` | One-time installer. Idempotent. |
| `kiosk-with-x.sh` | Generated wrapper that starts X on vt1. |
| `kiosk.service` | Systemd unit template. `USERNAME` placeholder gets substituted at install. |
| `kiosk-monitor.sh` + `.service` | Optional watchdog that restarts getty if X dies. |
| `wifi-watchdog.sh` + `.service` + `.timer` | Link watchdog: bounces Wi-Fi, then reboots, when the wireless link stays broken. |
| `restart-kiosk.sh` | Convenience wrapper for `systemctl restart kiosk.service`. |
| `99-vc4.conf` | Xorg config for Raspberry Pi 5's dual-DRM GPU. |
| `norandrprobe.c` | Source of the `LD_PRELOAD` shim given to mpv (see 6, platform notes). |
| `kiosk-extras-update` | Root tool that keeps `yt-dlp`, `deno` and (if present) Pi-hole current; see 7. |
| `kiosk-current-url` + `.service` | Small read-only HTTP service (port 8765): answers with the URL mpv is playing, or 503 when nothing plays. Lets another display mirror the kiosk. Reads the mpv IPC socket only; `kiosk.sh` does not know about it. |
| `*.url` | Playlists. `kiosk.url` is the active one (often a symlink to another). |
| `~/kiosk.url.state`, `~/kiosk.url.highlights`, `~/kiosk.url.removed` | Written by `kiosk.sh` on the Pi, not in the repo: dead-URL and highlights-only strike counts, and the URLs it retired. |

## 4. `kiosk.sh` runtime

This is where the interesting logic lives. The script is a couple hundred lines
of bash and does four things concurrently:

1. Runs `mpv` in the background with an IPC socket.
2. Runs a **highlight monitor** in the background.
3. Runs a **main loop** that picks URLs and reacts to events.
4. Installs a cleanup trap to tear everything down on exit.

### 4.1 Talking to mpv

`mpv` is started with `--idle --input-ipc-server=/tmp/mpvsocket`. `--idle` means
it never exits when a file ends; it just sits waiting for the next command.
Commands go in over a Unix socket using `socat`:

```bash
mpv_command() {
    echo "$1" | socat - "$MPV_SOCKET" 2>/dev/null
}
```

The commands used are:

- `loadfile "<url>" replace` — play this URL, discarding any current one. This
  is what gives seamless transitions: `mpv` downloads and buffers the next
  stream while still rendering the current one, then swaps in place.
- Property queries, wrapped by the `mpv_get <property>` helper, which sends the
  JSON `get_property` command and extracts the bare value from the response:
  - `idle-active` — is `mpv` showing nothing (the last `loadfile` failed)?
    Used to auto-skip broken URLs.
  - `time-pos` — playback position, used for stuck-playback detection.
  - `playback-time` — used by the highlight monitor to wait for playback.
  - `path`, `media-title` — string properties read with `mpv_get_string`, used
    by the dead-URL bookkeeping (is mpv playing what this script loaded, and
    what is it called).

mpv is started with `--no-audio` and
`--ytdl-format="bestvideo[height<=1080][vcodec^=avc1]/best[height<=1080]/best"`
(`YTDL_FORMAT`). Do not go back to plain `best`: current yt-dlp gets YouTube
live streams as separate video and audio with no pre-merged format, so `best`
matches nothing and every live stream fails to load. `idle-active` stays
`false` while a stream is loading (about 7 s to the first frame on a Pi 5), so
"idle" always means a load that really failed.
- `screenshot-to-file` — grabs a frame for the highlight monitor's OCR pass.

### 4.2 Shuffle state

The shuffle is an in-memory bash array plus an integer index:

```bash
SHUFFLE=()        # current shuffled order
SHUFFLE_POS=0    # next URL to play
```

Two functions manipulate it:

- **`reshuffle`** — reads the URL file, pipes through `shuf`, loads the result
  into `SHUFFLE` via `mapfile`, resets `SHUFFLE_POS=0`.
- **`rotate_to_next "<reason>"`** — the single entry point for "play the next
  URL". It:
  1. Compares the on-disk URL list (sorted) to the cached one (sorted).
  2. If they differ, or if the cursor reached the end of the shuffle, calls `reshuffle`.
  3. Picks `SHUFFLE[$SHUFFLE_POS]`, increments the cursor, logs with the given reason.
  4. Sends `loadfile` to mpv and resets `ELAPSED=0`.

This single helper replaces four near-identical code paths that existed in
earlier versions.

### 4.3 Main loop

The loop ticks every `CHECK_INTERVAL=2` seconds and checks, in order:

1. **Is `mpv` still running?** If not, exit so systemd restarts us.
2. **Is `mpv` idle?** (URL failed to load.) If yes: count the failure, ask why
   (dead-URL check, 4.7), back off if this is the `FAIL_THRESHOLD`-th failure
   in a row (4.9), then `rotate_to_next` and wait 5 s before the next tick.
3. **Did the rotation interval change** (first line of the URL file) **or the
   URL list itself?** The list is compared as sorted sets (via the
   `playlist_changed` helper) so any edit — add, remove, replace — is detected.
   If either changed, log it and `rotate_to_next`.
4. **Did the highlight monitor raise a flag?** If yes, clear the flag and
   `rotate_to_next`.
5. **Is playback stuck?** If `time-pos` hasn't advanced for
   `STUCK_THRESHOLD=8` consecutive checks (~16 s), `rotate_to_next`. When it
   does advance, the failure counter and back-off are reset and
   `note_playing` runs once per stream (4.7).
6. **Has `ELAPSED` reached the rotation interval?** If yes, `rotate_to_next`.
7. Sleep `CHECK_INTERVAL`, increment `ELAPSED` (only if >1 URL).

### 4.4 Highlight monitor

A background loop. After each rotation it waits for `mpv` to confirm playback,
runs a first check `HIGHLIGHT_INITIAL_DELAY=5` seconds later, then repeats
every `HIGHLIGHT_INTERVAL=60` seconds. Each check:

```
ask mpv to screenshot          (screenshot-to-file)
    │
    ▼
preprocess with ffmpeg          (4× upscale, grayscale, threshold at 180)
    │
    ▼
OCR with tesseract              (--psm 11: sparse text)
    │
    ▼
grep for SKIP_PATTERNS          ("HIGHLIGHT", "Stream currently offline", …)
    │
    ▼
if match: touch the flag file   (/tmp/kiosk_highlight_detected)
```

The flag file is how a background process signals the main loop without shared
memory. The main loop's check 5 above polls for it.

### 4.5 Logging

`log_message` prepends a timestamp and appends to `/tmp/kiosk.log`. Before each
write it checks the file size and rotates to `/tmp/kiosk.log.old` if the log
exceeds 1 MB. This keeps the kiosk safe on a read-mostly SD card without
needing `logrotate`.

### 4.6 Cleanup

A `trap` on `SIGINT`, `SIGTERM`, and `EXIT` kills the mpv and highlight-monitor
child processes, removes the IPC socket and temporary flag files, and exits.
This is important because systemd sends `SIGTERM` on restart, and a dangling
mpv process would hold tty1.

### 4.7 Dead-URL retirement

Live broadcasts end and get a new video ID, so playlist entries die over
time. The script removes them by itself, carefully:

1. **Why did it fail?** After a failed load, `gone_reason` runs
   `yt-dlp --simulate` on the URL and reads the error. Only errors matching
   `GONE_PATTERNS` (recording not available, video unavailable, private,
   removed, terminated…) make the URL a *suspect*. Errors matching
   `NOT_GONE_PATTERNS` (bot challenge, HTTP 429, time-outs, "try again
   later", "will begin", "offline") never do. A URL already struck today is
   not asked about again.
2. **Was YouTube working?** Suspects wait in `PENDING_DEAD` until the next
   stream is seen playing (`note_playing`); only then do they get a strike.
   Three failures in a row discard all suspects: that is a YouTube or network
   problem, not a playlist problem.
3. **Strikes.** At most one per day per URL, kept in `kiosk.url.state`
   (`id <TAB> strikes <TAB> last strike day <TAB> title`). A URL that plays
   again is reset to zero, and its title is cached each time it plays.
4. **Retirement.** At `DEAD_DAYS=3` strikes `retire_url` appends a line to
   `kiosk.url.removed` (date, URL, reason, last title seen), rewrites
   `kiosk.url` without it, and drops it from the in-memory shuffle so the
   playing stream is not interrupted by a "list changed" rotation.

`note_playing` only acts when mpv's `path` contains the ID of the URL this
script loaded, because `kiosk-extras-update` may load a stream too.

### 4.8 Highlights-only retirement

Some "live" streams replay recordings under a HIGHLIGHTS banner, some of
them only at the camera's night. The highlight monitor (4.4) writes what it
read and mpv's `path` at the time of the screenshot into its flag file. The
main loop ignores a flag whose path is not the current URL (the screenshot
was of the stream before a rotation); otherwise it skips the stream, and
when the text matches `HIGHLIGHT_STRIKE_PATTERN` (not for "offline" or
"connectivity" messages) `note_highlight` gives the URL a strike, one a day
at most, in `kiosk.url.highlights` (`id <TAB> strikes <TAB> last strike
day`). A showing that reaches its timer rotation without being skipped
forgives all strikes (`note_clean_showing`), so a stream that is live by day
and replays at night stays. At `HIGHLIGHT_DAYS=3` strikes the URL is retired
through the same `retire_url` as a dead one, with the reason "only
highlights on 3 days". The last URL of a list is never retired this way.
A replay with no banner on screen cannot be detected.

### 4.9 Back-off

YouTube sometimes answers an IP address with "Sign in to confirm you're not a
bot" for half an hour or so; then nothing loads. After `FAIL_THRESHOLD=5`
failed loads in a row, `backoff_wait` pauses `BACKOFF_START=120` s, doubling
up to `BACKOFF_MAX=900` s, instead of asking for a new stream every 5 s
(about 700 requests an hour, which does not help the case). The wait ends
early when the URL list changes on disk, and everything resets as soon as a
stream plays. The log says `Nothing loaded in N tries, backing off Ns`.

## 5. Configuration surface

Everything configurable lives at the top of `kiosk.sh` as shell variables:

| Variable | Default | Purpose |
|---|---|---|
| `URL_FILE` | `$(dirname $0)/kiosk.url` | Playlist location |
| `DEFAULT_URL` | hardcoded | Fallback if playlist is missing/empty |
| `MPV_SOCKET` | `/tmp/mpvsocket` | mpv IPC endpoint |
| `LOG_FILE` | `/tmp/kiosk.log` | Log file |
| `MAX_LOG_SIZE` | 1 MB | Rotation threshold |
| `HIGHLIGHT_INITIAL_DELAY` | 5 s | Delay before the first OCR check of a new URL |
| `HIGHLIGHT_INTERVAL` | 60 s | Steady-state OCR frequency |
| `SKIP_PATTERNS` | `HIGHLIGHT`, `Stream currently offline`, … | Regex fed to `grep -oiE` |
| `CHECK_INTERVAL` | 2 s | Main loop tick |
| `STUCK_THRESHOLD` | 8 checks (~16 s) | Frozen `time-pos` reads before rotating |
| `FAIL_THRESHOLD` | 5 | Failed loads in a row before backing off |
| `BACKOFF_START` / `BACKOFF_MAX` | 120 s / 900 s | First and longest back-off pause |
| `YTDL_FORMAT` | 1080p H.264 video only | Format rule handed to mpv/yt-dlp |
| `DEAD_DAYS` | 3 | Daily strikes before a dead URL is retired |
| `HIGHLIGHT_DAYS` / `HIGHLIGHT_STRIKE_PATTERN` | 3 / `HIGHLIGHT` | Daily strikes before a highlights-only URL is retired; which on-screen text counts |
| `HL_STATE_FILE` | `kiosk.url.highlights` next to the script | Highlights-only strike counts |
| `GONE_PATTERNS` / `NOT_GONE_PATTERNS` | regexes | Which yt-dlp errors mean "gone for good" and which never do |
| `STATE_FILE` / `REMOVED_FILE` | `kiosk.url.state` / `kiosk.url.removed` next to the script | Strike counts; retired URLs |

The rotation interval itself is read from the first line of `URL_FILE` at
runtime (e.g. `# 5` = 5 minutes) so it can change without restarting.

## 6. Platform notes

- Targets Raspberry Pi OS Bookworm (aarch64, bash 5.2, systemd).
- Uses `shuf`, `mapfile`, and bash regex — needs bash ≥ 4.
- `stat` is called with both BSD (`-f%z`) and GNU (`-c%s`) flags so the script
  is testable on macOS, though only Linux is a supported runtime.
- Requires X11 (started via `startx` on vt1). Wayland is not supported.
- `yt-dlp` must be the official build in `/usr/local/bin` together with `deno`
  as its JavaScript runtime; the Debian package is far too old for YouTube.
  `kiosk-setup.sh` installs both.
- mpv is started with `LD_PRELOAD=/home/realo/norandrprobe.so` (path
  hardcoded in `kiosk.sh`; built from `norandrprobe.c` by `kiosk-setup.sh`).
  The Raspberry Pi Mesa build (24.2.8 rpt1 and later) calls
  `xcb_randr_get_screen_resources` on every frame, which makes Xorg re-read the
  display's EDID (~55 ms a frame) and write the modelines to `Xorg.0.log`
  (~4 GB a day). The shim redirects that call to the `_current` variant.
  `LIBGL_DRI3_DISABLE=1` is not an alternative: mpv crashes on vc4 with DRI2.
  After a Mesa or mpv upgrade, check that `~/.local/share/xorg/Xorg.0.log`
  does not grow while a stream plays.

## 7. `kiosk-extras-update`

`apt` does not keep `yt-dlp` and `deno` current, and a new yt-dlp can change
which formats exist (the reason for `YTDL_FORMAT` above). `sudo
kiosk-extras-update` handles both, one tool at a time:

1. Compare the installed version with the project's latest GitHub release.
2. Download the new build to a temporary folder and verify the release
   checksum.
3. Test it **before** installing: it must resolve a random URL from
   `kiosk.url` at 720p or more with the `YTDL_FORMAT` rule read from
   `kiosk.sh`. The installed version is tried on the same URL first as a
   control; if that fails too (bot challenge, dead URL) the run is
   *inconclusive* and nothing changes. A new deno is handed to yt-dlp with
   `--js-runtimes deno:PATH`.
4. Install atomically, keeping the old binary as `<name>.prev`.
5. Make the running player load the tested URL and watch `time-pos` advance
   within 75 s. If it does not, `<name>.prev` goes back.

If Pi-hole is installed on the same machine it is updated too (`pihole -up`)
when `pihole -v` shows a newer version: DNS is tested before and after
(resolving, blocking, DNSSEC), an already unhealthy resolver is not updated,
and there is no revert because Pi-hole's updater offers none. The last line
reports the playlist: size, current dead-URL strikes, recently retired URLs.

`--check` reports without changing anything. Exit code 1 means a failed test,
a revert or a download problem; the log is `/var/log/kiosk-extras-update.log`.
Test hooks: `KEU_FORMAT=best` makes a new yt-dlp fail its stream test,
`KEU_SIMULATE_PLAYER_FAIL=1` forces the revert.
