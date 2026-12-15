#!/bin/bash
# Kiosk Setup Script
# Sets up a fullscreen video kiosk on Raspberry Pi OS (Bookworm).
# Run on a fresh install with network already configured.
#
# Usage: ./kiosk-setup.sh
# Do NOT run as root.

set -e

# ─── Preflight Checks ──────────────────────────────────────────────────────

if [ "$EUID" -eq 0 ]; then
    echo "Error: Do not run this script as root."
    echo "Usage: ./kiosk-setup.sh"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
USER_HOME="$HOME"
USERNAME="$(whoami)"

echo "=========================================="
echo "Kiosk Setup Script"
echo "=========================================="
echo ""
echo "User:  $USERNAME"
echo "Home:  $USER_HOME"
echo "Repo:  $SCRIPT_DIR"
echo ""

# ─── Install Packages ──────────────────────────────────────────────────────

echo "Installing required packages..."
sudo apt-get update -qq
sudo apt-get install -y unclutter socat mpv xorg xinit tesseract-ocr ffmpeg tcpdump jq \
    curl unzip gcc libc6-dev python3
echo ""

# ─── Tools apt does not provide (or provides too old) ──────────────────────
# YouTube needs a current yt-dlp plus a JavaScript runtime; Debian's yt-dlp is
# years behind. Both go to /usr/local/bin and are kept current afterwards by
# kiosk-extras-update (tested before install, reverted when the player fails).

if [ ! -x /usr/local/bin/yt-dlp ]; then
    echo "Installing yt-dlp (official build) to /usr/local/bin..."
    curl -fsSL -o /tmp/yt-dlp.new https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp
    sudo install -m 755 /tmp/yt-dlp.new /usr/local/bin/yt-dlp && rm -f /tmp/yt-dlp.new
fi
echo "  yt-dlp: $(/usr/local/bin/yt-dlp --version)"

if [ ! -x /usr/local/bin/deno ]; then
    echo "Installing deno (JavaScript runtime for yt-dlp) to /usr/local/bin..."
    DENO_ZIP="deno-$(uname -m)-unknown-linux-gnu.zip"
    curl -fsSL -o "/tmp/$DENO_ZIP" "https://github.com/denoland/deno/releases/latest/download/$DENO_ZIP"
    unzip -q -o "/tmp/$DENO_ZIP" -d /tmp/deno-new
    sudo install -m 755 /tmp/deno-new/deno /usr/local/bin/deno && rm -rf /tmp/deno-new "/tmp/$DENO_ZIP"
fi
echo "  deno:   $(/usr/local/bin/deno --version | head -1)"

sudo install -m 755 "$SCRIPT_DIR/kiosk-extras-update" /usr/local/sbin/kiosk-extras-update
echo "  Installed: /usr/local/sbin/kiosk-extras-update"

# Read-only HTTP service (port 8765) that answers with the URL mpv is playing,
# so another display can show the same stream. It only reads the mpv socket.
sudo install -m 755 "$SCRIPT_DIR/kiosk-current-url" /usr/local/bin/kiosk-current-url
sed "s|USERNAME|$USERNAME|g" "$SCRIPT_DIR/kiosk-current-url.service" \
    | sudo tee /etc/systemd/system/kiosk-current-url.service > /dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now kiosk-current-url.service
echo "  Installed: /usr/local/bin/kiosk-current-url (kiosk-current-url.service, port 8765)"

# LD_PRELOAD shim that kiosk.sh gives to mpv (see norandrprobe.c). Rebuilt only
# when missing or older than its source.
if [ ! -f "$USER_HOME/norandrprobe.so" ] || [ "$SCRIPT_DIR/norandrprobe.c" -nt "$USER_HOME/norandrprobe.so" ]; then
    gcc -O2 -shared -fPIC -o "$USER_HOME/norandrprobe.so" "$SCRIPT_DIR/norandrprobe.c" -ldl
    cp "$SCRIPT_DIR/norandrprobe.c" "$USER_HOME/norandrprobe.c"
    echo "  Built: $USER_HOME/norandrprobe.so"
fi
echo ""

# ─── Copy Scripts ───────────────────────────────────────────────────────────

echo "Copying scripts to $USER_HOME..."

for script in kiosk.sh kiosk-monitor.sh restart-kiosk.sh; do
    if [ -f "$SCRIPT_DIR/$script" ]; then
        cp "$SCRIPT_DIR/$script" "$USER_HOME/$script"
        chmod +x "$USER_HOME/$script"
        echo "  Copied: $script"
    else
        echo "  Error: $script not found in repo"
        exit 1
    fi
done

# Copy all .url files from repo
for url_file in "$SCRIPT_DIR"/*.url; do
    if [ -f "$url_file" ]; then
        cp "$url_file" "$USER_HOME/$(basename "$url_file")"
        echo "  Copied: $(basename "$url_file")"
    fi
done
echo ""

# ─── Generate kiosk-with-x.sh ──────────────────────────────────────────────

echo "Generating kiosk-with-x.sh..."
sed "s|USERNAME|$USERNAME|g" "$SCRIPT_DIR/kiosk-with-x.sh" > "$USER_HOME/kiosk-with-x.sh"
chmod +x "$USER_HOME/kiosk-with-x.sh"
echo "  Created: $USER_HOME/kiosk-with-x.sh"
echo ""

# ─── Select URL File ───────────────────────────────────────────────────────

echo "Available URL files:"
URL_FILES=()
i=1
for url_file in "$USER_HOME"/*.url; do
    if [ -f "$url_file" ]; then
        name=$(basename "$url_file")
        URL_FILES+=("$name")
        url_count=$(grep -v '^[[:space:]]*$' "$url_file" | grep -vc '^#' || true)
        echo "  $i) $name ($url_count URLs)"
        i=$((i + 1))
    fi
done
echo ""

if [ ${#URL_FILES[@]} -eq 0 ]; then
    echo "No .url files found. Creating default kiosk.url..."
    cat > "$USER_HOME/kiosk.url" << 'EOF'
# 1
https://www.youtube.com/watch?v=AeMUdOPFcXI
EOF
    echo "  Created: kiosk.url with default URL"
else
    SELECTED=""
    while [ -z "$SELECTED" ]; do
        read -p "Select URL file to use as kiosk.url [1-${#URL_FILES[@]}]: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le ${#URL_FILES[@]} ]; then
            SELECTED="${URL_FILES[$((choice - 1))]}"
        else
            echo "  Invalid choice. Enter a number between 1 and ${#URL_FILES[@]}."
        fi
    done

    if [ "$SELECTED" = "kiosk.url" ]; then
        echo "  Using existing kiosk.url"
    else
        rm -f "$USER_HOME/kiosk.url"
        ln -s "$USER_HOME/$SELECTED" "$USER_HOME/kiosk.url"
        echo "  Linked: kiosk.url -> $SELECTED"
    fi
fi
echo ""

# ─── Install Systemd Services ──────────────────────────────────────────────

echo "Installing systemd services..."

sed "s|USERNAME|$USERNAME|g" "$SCRIPT_DIR/kiosk.service" \
    | sudo tee /etc/systemd/system/kiosk.service > /dev/null
echo "  Installed: kiosk.service"

sed "s|USERNAME|$USERNAME|g" "$SCRIPT_DIR/kiosk-monitor.service" \
    | sudo tee /etc/systemd/system/kiosk-monitor.service > /dev/null
echo "  Installed: kiosk-monitor.service (not enabled)"

sudo install -m 755 "$SCRIPT_DIR/wifi-watchdog.sh" /usr/local/sbin/wifi-watchdog.sh
sudo cp "$SCRIPT_DIR/wifi-watchdog.service" /etc/systemd/system/wifi-watchdog.service
sudo cp "$SCRIPT_DIR/wifi-watchdog.timer"   /etc/systemd/system/wifi-watchdog.timer
echo "  Installed: wifi-watchdog.sh, wifi-watchdog.service, wifi-watchdog.timer"
echo ""

# ─── Install Xorg Configuration ───────────────────────────────────────────

echo "Installing Xorg configuration..."
sudo mkdir -p /etc/X11/xorg.conf.d
sudo cp "$SCRIPT_DIR/99-vc4.conf" /etc/X11/xorg.conf.d/99-vc4.conf
echo "  Installed: /etc/X11/xorg.conf.d/99-vc4.conf"
echo ""

# ─── Configure Autologin ───────────────────────────────────────────────────

echo "Configuring autologin on tty1..."
sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf > /dev/null << EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USERNAME --noclear %I \$TERM
Type=idle
EOF
echo "  Created: autologin.conf"
echo ""

# ─── Enable Services ───────────────────────────────────────────────────────

echo "Enabling kiosk service..."
sudo systemctl daemon-reload
sudo systemctl enable kiosk.service
sudo systemctl enable --now wifi-watchdog.timer
echo ""

# ─── Summary ────────────────────────────────────────────────────────────────

echo "=========================================="
echo "Kiosk Setup Complete!"
echo "=========================================="
echo ""
echo "Installed files:"
echo "  $USER_HOME/kiosk.sh"
echo "  $USER_HOME/kiosk-with-x.sh"
echo "  $USER_HOME/kiosk-monitor.sh"
echo "  $USER_HOME/restart-kiosk.sh"
if [ -L "$USER_HOME/kiosk.url" ]; then
    echo "  $USER_HOME/kiosk.url -> $(readlink "$USER_HOME/kiosk.url")"
else
    echo "  $USER_HOME/kiosk.url"
fi
echo ""
echo "Systemd services:"
echo "  kiosk.service          (enabled, starts on boot)"
echo "  kiosk-monitor.service  (installed, not enabled)"
echo "  wifi-watchdog.timer    (enabled, runs /usr/local/sbin/wifi-watchdog.sh every minute)"
echo ""
echo "Also installed: /usr/local/bin/yt-dlp, /usr/local/bin/deno,"
echo "  /usr/local/sbin/kiosk-extras-update (run it with sudo to update them)"
echo ""
echo "Next steps:"
echo "  1. Reboot to start the kiosk: sudo reboot"
echo "  2. Edit URLs: nano $USER_HOME/kiosk.url"
echo "  3. View logs: tail -f /tmp/kiosk.log"
echo "  4. Restart kiosk: sudo systemctl restart kiosk.service"
echo ""
