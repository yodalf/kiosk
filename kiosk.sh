#!/bin/bash
xset -dpms      # Disable DPMS (Energy Star) features
xset s off      # Disable screen saver
xset s noblank  # Don't blank the video device
unclutter &     # Hide mouse cursor (install with: sudo apt install unclutter)
# Run X at 1080p even on a 4K display: the streams are 1080p, and GL-upscaling
# to 4K makes the Pi 5 VO miss vsync (~12 dropped frames/s of constant judder).
# Let the TV do the upscale instead. No-op if the mode is unavailable.
xrandr --size 1920x1080 2>/dev/null

# ─── Configuration ─────────────────────────────────────────────────────────

URL_FILE="$(dirname "$0")/kiosk.url"
DEFAULT_URL="https://www.youtube.com/watch?v=AeMUdOPFcXI"
MPV_SOCKET="/tmp/mpvsocket"
LOG_FILE="/tmp/kiosk.log"
MAX_LOG_SIZE=1048576  # 1 MB
HIGHLIGHT_SCREENSHOT="/tmp/kiosk_highlight.png"
HIGHLIGHT_INTERVAL=60
HIGHLIGHT_INITIAL_DELAY=5
HIGHLIGHT_DETECTED_FLAG="/tmp/kiosk_highlight_detected"
URL_STARTED_FLAG="/tmp/kiosk_url_started"
SKIP_PATTERNS="HIGHLIGHT|Stream\s+currently\s+offline|slight\s+connectivity\s+interruption"
CHECK_INTERVAL=2
STUCK_THRESHOLD=8  # consecutive frozen time-pos reads before rotating (~16s at CHECK_INTERVAL=2)
# Back-off when nothing loads (e.g. YouTube answers "Sign in to confirm you're
# not a bot" to every request): after FAIL_THRESHOLD loads in a row that left
# mpv idle, pause before trying again, doubling the pause up to BACKOFF_MAX.
# Without this the loop asked YouTube for a stream every 5 s, ~700 times an hour.
FAIL_THRESHOLD=5
BACKOFF_START=120
BACKOFF_MAX=900
# YouTube's "not a bot" spells come almost only in the early morning, so change
# streams less often then: from SLOW_FROM up to (not including) SLOW_TO, local
# hours, a stream stays at least SLOW_MINUTES. Set both hours equal to disable.
SLOW_FROM=3
SLOW_TO=6
SLOW_MINUTES=30
# 1080p H.264 video only (no audio wanted). Current yt-dlp offers live streams
# as separate video and audio; the pre-merged "best" no longer exists there, so
# plain "best" fails. Falls back to a pre-merged stream if there is no split one.
YTDL_FORMAT="bestvideo[height<=1080][vcodec^=avc1]/best[height<=1080]/best"

# Dead-URL handling. A load that fails is asked "why" through yt-dlp. Only a
# "gone" answer counts, and only when the next stream then plays (so YouTube
# and the network were fine). One strike per day at most; a stream that plays
# again is forgiven. After DEAD_DAYS strikes the URL is moved from kiosk.url
# to kiosk.url.removed (date, URL, reason, last known title).
DEAD_DAYS=3
STATE_FILE="$(dirname "$0")/kiosk.url.state"      # id <TAB> strikes <TAB> last strike day <TAB> title
REMOVED_FILE="$(dirname "$0")/kiosk.url.removed"
GONE_PATTERNS='recording is not available|video is unavailable|video unavailable|private video|has been removed|has been terminated|no longer available|does not exist'
NOT_GONE_PATTERNS='not a bot|sign in to confirm|too many requests|HTTP Error 429|try again later|isn.t available|timed out|unable to download|will begin|offline'
PENDING_DEAD=()   # "url<TAB>reason" of failed loads waiting for the next success
# Highlights-only handling. Some "live" streams replay recordings under a
# HIGHLIGHTS banner; the highlight monitor skips them. A stream skipped that
# way gets one strike per day at most, a showing that runs its full time
# without the banner forgives them, and at HIGHLIGHT_DAYS strikes the URL is
# retired like a dead one. Streams that are live by day and replay at night
# therefore stay in the list.
HIGHLIGHT_DAYS=3
HIGHLIGHT_STRIKE_PATTERN="HIGHLIGHT"
HL_STATE_FILE="$(dirname "$0")/kiosk.url.highlights"   # id <TAB> strikes <TAB> last strike day
OK_MARKED=""

# In-memory shuffle state
SHUFFLE=()
SHUFFLE_POS=0

# Stuck-playback detection state
LAST_TIME_POS=""
STUCK_COUNT=0

# Load-failure back-off state
FAIL_COUNT=0
BACKOFF=$BACKOFF_START

# ─── Helpers ───────────────────────────────────────────────────────────────

log_message() {
	if [ -f "$LOG_FILE" ]; then
		local size
		size=$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null)
		if [ "$size" -ge "$MAX_LOG_SIZE" ]; then
			mv "$LOG_FILE" "${LOG_FILE}.old"
		fi
	fi
	echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$LOG_FILE"
}

mpv_command() {
	echo "$1" | socat - "$MPV_SOCKET" 2>/dev/null
}

# Query an mpv property over IPC. Prints the bare value (e.g. "12.3", "true"),
# or nothing if mpv is unreachable or the property is unavailable.
mpv_get() {
	mpv_command '{"command": ["get_property", "'"$1"'"]}' \
		| grep -oE '"data":[a-zA-Z0-9.-]+' | head -1 | cut -d: -f2
}

# Like mpv_get, for string properties (media-title, path).
mpv_get_string() {
	mpv_command '{"command": ["get_property", "'"$1"'"]}' \
		| grep -oE '"data":"[^"]*"' | head -1 | cut -d: -f2- | sed 's/^"//; s/"$//'
}

# ─── Dead-URL bookkeeping ──────────────────────────────────────────────────

url_id() {
	echo "$1" | grep -oE '(v=|/live/|youtu\.be/)[A-Za-z0-9_-]{11}' | tail -1 | grep -oE '[A-Za-z0-9_-]{11}$'
}

state_field() {  # state_field <id> <column number>
	[ -f "$STATE_FILE" ] && awk -F'\t' -v id="$1" -v n="$2" '$1==id{print $n}' "$STATE_FILE"
}

state_put() {  # state_put <id> <strikes> <day> <title>
	{
		[ -f "$STATE_FILE" ] && awk -F'\t' -v id="$1" '$1!=id' "$STATE_FILE"
		printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
	} > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# Why did this URL not load? Logs yt-dlp's answer, whatever it is, and prints
# the reason when it is a "gone" one.
gone_reason() {
	local err
	err=$(timeout 60 yt-dlp --no-warnings --no-playlist --simulate -f "$YTDL_FORMAT" -- "$1" 2>&1 >/dev/null \
		| grep '^ERROR' | tail -1 | sed -E 's/^ERROR: (\[[a-z]+\] )?[A-Za-z0-9_-]+: //' | tr -d '\t' | cut -c1-120)
	log_message "Load failed: $1 (${err:-no error from yt-dlp: it resolves now, or took over 60s})"
	[ -n "$err" ] || return 1
	echo "$err" | grep -qiE "$NOT_GONE_PATTERNS" && return 1
	echo "$err" | grep -qiE "$GONE_PATTERNS" || return 1
	echo "$err"
}

# Called when a load left mpv idle. FAIL_COUNT already includes this failure.
note_failed_load() {
	local url=$1 reason
	if [ "$FAIL_COUNT" -ge 3 ]; then
		# Several failures in a row: YouTube or the network, not the URLs.
		[ ${#PENDING_DEAD[@]} -gt 0 ] && log_message "Dead-URL check: ${FAIL_COUNT} failures in a row, forgetting ${#PENDING_DEAD[@]} suspect(s)"
		PENDING_DEAD=()
		return
	fi
	[ -n "$(url_id "$url")" ] || return
	# Already struck today: no need to ask YouTube again.
	[ "$(state_field "$(url_id "$url")" 3)" = "$(date +%F)" ] && return
	if reason=$(gone_reason "$url"); then
		PENDING_DEAD+=("$url"$'\t'"$reason")
		log_message "Dead-URL suspect: $url ($reason)"
	fi
}

# Move a URL out of the list for good.
retire_url() {  # retire_url <url> <reason> [what it was, for the log]
	local url=$1 reason=$2 what=${3:-dead URL after ${DEAD_DAYS} days} id title new=() i pos=$SHUFFLE_POS
	id=$(url_id "$url")
	title=$(state_field "$id" 4)
	printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M')" "$(echo "$url" | tr -d ' ')" "$reason" "${title:-title never seen}" >> "$REMOVED_FILE"
	grep -vF -- "$id" "$URL_FILE" > "$URL_FILE.tmp" && cat "$URL_FILE.tmp" > "$URL_FILE"
	rm -f "$URL_FILE.tmp"
	[ -f "$STATE_FILE" ] && awk -F'\t' -v id="$id" '$1!=id' "$STATE_FILE" > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
	hl_put "$id" 0 ""
	# Drop it from the running shuffle too, so the list change causes no switch.
	for i in "${!SHUFFLE[@]}"; do
		if [[ "${SHUFFLE[$i]}" == *"$id"* ]]; then
			[ "$i" -lt "$SHUFFLE_POS" ] && pos=$((pos - 1))
		else
			new+=("${SHUFFLE[$i]}")
		fi
	done
	SHUFFLE=("${new[@]}")
	SHUFFLE_POS=$pos
	log_message "RETIRED ${what}: $url ($reason) -> $(basename "$REMOVED_FILE")"
}

# ─── Highlights-only bookkeeping ───────────────────────────────────────────

hl_field() {  # hl_field <id> <column number>
	[ -f "$HL_STATE_FILE" ] && awk -F'\t' -v id="$1" -v n="$2" '$1==id{print $n}' "$HL_STATE_FILE"
}

hl_put() {  # hl_put <id> <strikes> <day>; 0 strikes drops the line
	[ -f "$HL_STATE_FILE" ] || [ "$2" -gt 0 ] || return 0
	{
		[ -f "$HL_STATE_FILE" ] && awk -F'\t' -v id="$1" '$1!=id' "$HL_STATE_FILE"
		[ "$2" -gt 0 ] && printf '%s\t%s\t%s\n' "$1" "$2" "$3"
	} > "$HL_STATE_FILE.tmp"
	mv "$HL_STATE_FILE.tmp" "$HL_STATE_FILE"
}

# Called when the monitor skipped the current stream for a highlights banner.
note_highlight() {
	local url=$1 matched=$2 id day strikes
	id=$(url_id "$url")
	[ -n "$id" ] || return
	day=$(date +%F)
	[ "$(hl_field "$id" 3)" = "$day" ] && return
	strikes=$(( $(hl_field "$id" 2 | grep -E '^[0-9]+$' || echo 0) + 1 ))
	# Never empty the list.
	if [ "$strikes" -ge "$HIGHLIGHT_DAYS" ] && [ "$(read_urls | wc -l)" -gt 1 ]; then
		retire_url "$url" "only highlights on ${HIGHLIGHT_DAYS} days (\"$matched\" on screen)" "highlights-only URL after ${HIGHLIGHT_DAYS} days"
	else
		hl_put "$id" "$strikes" "$day"
		log_message "Highlights strike ${strikes}/${HIGHLIGHT_DAYS}: $url"
	fi
}

# Called when a stream ran its full time without being skipped.
note_clean_showing() {
	local id strikes
	id=$(url_id "$1")
	[ -n "$id" ] || return
	strikes=$(hl_field "$id" 2)
	[ "${strikes:-0}" -gt 0 ] || return
	hl_put "$id" 0 ""
	log_message "Highlights check: $1 showed live for a full turn, ${strikes} strike(s) forgiven"
}

# Called once per stream when it is seen playing.
note_playing() {
	local id title strikes day entry url reason last
	[ -n "$OK_MARKED" ] && return
	id=$(url_id "$CURRENT_URL")
	# Only if mpv really plays what this script loaded (the updater may load a stream too).
	[[ -n "$id" && "$(mpv_get_string path)" == *"$id"* ]] || return
	OK_MARKED=1
	title=$(mpv_get_string media-title | tr -d '\t' | cut -c1-80)
	strikes=$(state_field "$id" 2)
	[ "${strikes:-0}" -gt 0 ] && log_message "Dead-URL check: $CURRENT_URL plays again, ${strikes} strike(s) forgiven"
	state_put "$id" 0 "" "${title:-$(state_field "$id" 4)}"
	# A stream plays, so the failures just before it were about those URLs.
	day=$(date +%F)
	for entry in "${PENDING_DEAD[@]}"; do
		url=${entry%%$'\t'*}; reason=${entry#*$'\t'}
		id=$(url_id "$url")
		last=$(state_field "$id" 3)
		[ "$last" = "$day" ] && continue
		strikes=$(( $(state_field "$id" 2 | grep -E '^[0-9]+$' || echo 0) + 1 ))
		if [ "$strikes" -ge "$DEAD_DAYS" ]; then
			retire_url "$url" "$reason"
		else
			state_put "$id" "$strikes" "$day" "$(state_field "$id" 4)"
			log_message "Dead-URL strike ${strikes}/${DEAD_DAYS}: $url ($reason)"
		fi
	done
	PENDING_DEAD=()
}

# Seconds a stream stays up at the given hour (default: now).
rotation_seconds() {
	local hour=$1 slow=$((SLOW_MINUTES * 60))
	[ -n "$hour" ] || printf -v hour '%(%H)T' -1
	hour=$((10#$hour))
	if [ "$hour" -ge "$SLOW_FROM" ] && [ "$hour" -lt "$SLOW_TO" ] && [ "$slow" -gt "$ROTATION_INTERVAL" ]; then
		echo "$slow"
	else
		echo "$ROTATION_INTERVAL"
	fi
}

read_rotation_interval() {
	local minutes=1
	if [ -f "$URL_FILE" ]; then
		local first_line
		first_line=$(head -n 1 "$URL_FILE")
		[[ "$first_line" =~ ^#[[:space:]]+([0-9]+) ]] && minutes="${BASH_REMATCH[1]}"
	fi
	echo "$minutes"
}

read_urls() {
	if [ -f "$URL_FILE" ]; then
		grep -v '^[[:space:]]*$' "$URL_FILE" | grep -v '^#'
	else
		echo "$DEFAULT_URL"
	fi
}

# True when the on-disk URL list differs from the cached shuffle (any edit —
# add, remove, replace — compared as sorted sets).
playlist_changed() {
	[ "$(read_urls | sort)" != "$(printf '%s\n' "${SHUFFLE[@]}" | sort)" ]
}

reshuffle() {
	mapfile -t SHUFFLE < <(read_urls | shuf)
	[ ${#SHUFFLE[@]} -eq 0 ] && SHUFFLE=("$DEFAULT_URL")
	# Avoid replaying the URL we just had — swap with next position if needed.
	if [ ${#SHUFFLE[@]} -gt 1 ] && [ "${SHUFFLE[0]}" = "$CURRENT_URL" ]; then
		local tmp="${SHUFFLE[0]}"
		SHUFFLE[0]="${SHUFFLE[1]}"
		SHUFFLE[1]="$tmp"
	fi
	SHUFFLE_POS=0
	log_message "Created new shuffle with ${#SHUFFLE[@]} URLs"
}

# Pick next URL (reshuffling as needed), load it, and reset the rotation timer.
rotate_to_next() {
	local reason="${1:-Rotating}"
	if playlist_changed || [ "$SHUFFLE_POS" -ge "${#SHUFFLE[@]}" ]; then
		reshuffle
	fi
	CURRENT_URL="${SHUFFLE[$SHUFFLE_POS]}"
	SHUFFLE_POS=$((SHUFFLE_POS + 1))
	log_message "${reason}: $CURRENT_URL (shuffle ${SHUFFLE_POS}/${#SHUFFLE[@]})"
	mpv_command "loadfile \"$CURRENT_URL\" replace" > /dev/null
	rm -f "$URL_STARTED_FLAG"
	ELAPSED=0
	LAST_TIME_POS=""
	STUCK_COUNT=0
	OK_MARKED=""
}

# Wait out a back-off pause, but stop waiting as soon as the URL list changes.
backoff_wait() {
	local waited=0
	log_message "Nothing loaded in ${FAIL_COUNT} tries, backing off ${BACKOFF}s"
	while [ "$waited" -lt "$BACKOFF" ]; do
		kill -0 $MPV_PID 2>/dev/null || return
		if playlist_changed; then
			log_message "URL list changed during back-off, resuming"
			BACKOFF=$BACKOFF_START
			FAIL_COUNT=0
			return
		fi
		sleep 5
		waited=$((waited + 5))
	done
	BACKOFF=$((BACKOFF * 2))
	[ "$BACKOFF" -gt "$BACKOFF_MAX" ] && BACKOFF=$BACKOFF_MAX
	FAIL_COUNT=0
}

# ─── Highlight monitor (background) ────────────────────────────────────────

# Background loop: screenshot via mpv, OCR it, flag if a skip pattern appears.
# Waits for mpv to confirm playback, then OCRs once ${HIGHLIGHT_INITIAL_DELAY}s
# after start, and every ${HIGHLIGHT_INTERVAL}s thereafter.
highlight_monitor() {
	log_message "Highlight monitor started (first check ${HIGHLIGHT_INITIAL_DELAY}s after playback, then every ${HIGHLIGHT_INTERVAL}s)"
	local proc="${HIGHLIGHT_SCREENSHOT%.png}_proc.png"
	local attempt=0
	local last_started_at=0
	while true; do
		# Wait for mpv to be playing.
		if ! [[ "$(mpv_get playback-time)" =~ ^[0-9] ]]; then
			sleep 2
			continue
		fi

		# First confirmation after a rotate: stamp the flag as "playback start".
		[ -f "$URL_STARTED_FLAG" ] || touch "$URL_STARTED_FLAG"

		local started_at now age
		started_at=$(stat -f%m "$URL_STARTED_FLAG" 2>/dev/null || stat -c%Y "$URL_STARTED_FLAG" 2>/dev/null)

		# New URL → wait the initial delay; otherwise wait the steady-state interval.
		if [ "$started_at" != "$last_started_at" ]; then
			attempt=0
			last_started_at=$started_at
			sleep "$HIGHLIGHT_INITIAL_DELAY"
		else
			sleep "$HIGHLIGHT_INTERVAL"
		fi
		attempt=$((attempt + 1))

		now=$(date +%s)
		age=$((now - started_at))

		local shot_path
		shot_path=$(mpv_get_string path)
		rm -f "$HIGHLIGHT_SCREENSHOT"
		mpv_command '{"command": ["screenshot-to-file", "'"$HIGHLIGHT_SCREENSHOT"'", "video"]}' > /dev/null
		sleep 1
		[ -f "$HIGHLIGHT_SCREENSHOT" ] || continue

		ffmpeg -y -i "$HIGHLIGHT_SCREENSHOT" -vf "scale=iw*4:ih*4,format=gray,lutyuv=y=if(gt(val\,180)\,255\,0)" "$proc" 2>/dev/null
		local ocr matched
		# A time limit: on 2026-12-21 one image kept tesseract at 100% CPU
		# for 26 minutes and heated the Pi. A killed run reads as no match.
		ocr=$(timeout -k 5 60 tesseract "$proc" stdout --psm 11 2>/dev/null)
		rm -f "$proc" "$HIGHLIGHT_SCREENSHOT"
		matched=$(echo "$ocr" | grep -oiE "$SKIP_PATTERNS" | head -1)
		log_message "OCR attempt=$attempt age=${age}s matched=${matched:-none}"
		if [ -n "$matched" ]; then
			# What was read, and on which stream (the main loop checks both).
			printf '%s\t%s\n' "$matched" "$shot_path" > "$HIGHLIGHT_DETECTED_FLAG.tmp" \
				&& mv "$HIGHLIGHT_DETECTED_FLAG.tmp" "$HIGHLIGHT_DETECTED_FLAG"
		fi
	done
}

cleanup() {
	log_message "Shutting down kiosk"
	[ -n "$HIGHLIGHT_PID" ] && kill "$HIGHLIGHT_PID" 2>/dev/null && wait "$HIGHLIGHT_PID" 2>/dev/null
	[ -n "$MPV_PID" ] && kill "$MPV_PID" 2>/dev/null && wait "$MPV_PID" 2>/dev/null
	rm -f "$MPV_SOCKET" "$HIGHLIGHT_SCREENSHOT" "$HIGHLIGHT_DETECTED_FLAG" "$URL_STARTED_FLAG"
	exit 0
}

trap cleanup SIGINT SIGTERM EXIT

# ─── Startup ───────────────────────────────────────────────────────────────

echo "Starting mpv in kiosk mode with IPC..."
# norandrprobe.so: stop Mesa (Raspberry Pi patch, 24.2.8 rpt1+) from making Xorg
# re-probe the TV's EDID on every frame, which stalls ~55 ms/frame and grows
# ~/.local/share/xorg/Xorg.0.log by ~4 GB/day.  See norandrprobe.c.
LD_PRELOAD=/home/realo/norandrprobe.so mpv --idle \
	--force-window \
	--fullscreen \
	--no-osd-bar \
	--osd-level=0 \
	--no-border \
	--ytdl-format="$YTDL_FORMAT" \
	--no-audio \
	--input-ipc-server="$MPV_SOCKET" \
	--hwdec=auto \
	--really-quiet &
MPV_PID=$!

echo "Waiting for mpv to initialize..."
TIMEOUT=10
while [ ! -S "$MPV_SOCKET" ] && [ $TIMEOUT -gt 0 ]; do
	sleep 0.5
	TIMEOUT=$((TIMEOUT - 1))
	if ! kill -0 $MPV_PID 2>/dev/null; then
		echo "Error: mpv failed to start" >&2
		exit 1
	fi
done
[ -S "$MPV_SOCKET" ] || { echo "Error: mpv socket not created" >&2; exit 1; }
echo "mpv started successfully"

rm -f "$HIGHLIGHT_DETECTED_FLAG" "$URL_STARTED_FLAG"
highlight_monitor &
HIGHLIGHT_PID=$!

ROTATION_MINUTES=$(read_rotation_interval)
ROTATION_INTERVAL=$((ROTATION_MINUTES * 60))
rotate_to_next "Starting kiosk"
echo "Starting kiosk with ${#SHUFFLE[@]} URLs, rotation every ${ROTATION_MINUTES} minute(s)"

# ─── Main loop ─────────────────────────────────────────────────────────────

ELAPSED=0
log_message "Entering main monitoring loop"
while true; do
	if ! kill -0 $MPV_PID 2>/dev/null; then
		log_message "Error: mpv process died, exiting"
		exit 1
	fi

	# mpv went idle (URL failed to load) -> skip
	if [ "$(mpv_get idle-active)" = "true" ]; then
		FAIL_COUNT=$((FAIL_COUNT + 1))
		note_failed_load "$CURRENT_URL"
		[ "$FAIL_COUNT" -ge "$FAIL_THRESHOLD" ] && backoff_wait
		rotate_to_next "mpv idle, skipping"
		sleep 5
		continue
	fi

	# URL list or rotation interval changed on disk -> rotate now
	NEW_MINUTES=$(read_rotation_interval)
	CONFIG_CHANGED=""
	if [ "$NEW_MINUTES" != "$ROTATION_MINUTES" ]; then
		log_message "Rotation interval changed (${ROTATION_MINUTES} -> ${NEW_MINUTES} minute(s))"
		ROTATION_MINUTES=$NEW_MINUTES
		ROTATION_INTERVAL=$((NEW_MINUTES * 60))
		CONFIG_CHANGED=1
	fi
	if playlist_changed; then
		log_message "URL list changed"
		CONFIG_CHANGED=1
	fi
	[ -n "$CONFIG_CHANGED" ] && rotate_to_next "Switching after config change"

	# Highlight detected -> switch immediately
	if [ -f "$HIGHLIGHT_DETECTED_FLAG" ]; then
		IFS=$'\t' read -r HL_MATCHED HL_PATH < "$HIGHLIGHT_DETECTED_FLAG"
		rm -f "$HIGHLIGHT_DETECTED_FLAG"
		HL_ID=$(url_id "$CURRENT_URL")
		if [[ -n "$HL_ID" && -n "$HL_PATH" && "$HL_PATH" != *"$HL_ID"* ]]; then
			# The screenshot was of the stream before this one: nothing to skip.
			log_message "Highlight flag was for the previous stream, ignored"
		else
			echo "$HL_MATCHED" | grep -qiE "$HIGHLIGHT_STRIKE_PATTERN" && note_highlight "$CURRENT_URL" "$HL_MATCHED"
			rotate_to_next "HIGHLIGHT detected"
		fi
	fi

	# Stuck playback: rotate if time-pos hasn't advanced for STUCK_THRESHOLD checks.
	TIME_POS=$(mpv_get time-pos)
	if [[ "$TIME_POS" =~ ^[0-9] ]]; then
		if [ "$TIME_POS" = "$LAST_TIME_POS" ]; then
			STUCK_COUNT=$((STUCK_COUNT + 1))
			if [ "$STUCK_COUNT" -ge "$STUCK_THRESHOLD" ]; then
				rotate_to_next "Stuck playback (time-pos frozen at $TIME_POS for $((STUCK_COUNT * CHECK_INTERVAL))s)"
				continue
			fi
		else
			STUCK_COUNT=0
			LAST_TIME_POS=$TIME_POS
			# Something is playing: forget earlier load failures.
			FAIL_COUNT=0
			BACKOFF=$BACKOFF_START
			note_playing
		fi
	fi

	# Timer-based rotation (only if multiple URLs)
	if [ ${#SHUFFLE[@]} -gt 1 ] && [ "$ELAPSED" -ge "$(rotation_seconds)" ]; then
		note_clean_showing "$CURRENT_URL"
		rotate_to_next "Timer rotation"
	fi

	sleep $CHECK_INTERVAL
	[ ${#SHUFFLE[@]} -gt 1 ] && ELAPSED=$((ELAPSED + CHECK_INTERVAL))
done
