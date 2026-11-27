#!/usr/bin/env bash
# LocalDeck for World of Warcraft - full installer.
#
#   ./install.sh                 set everything up (asks before anything big)
#   ./install.sh --wow "PATH"    use this WoW game-flavour folder, e.g. ".../World of Warcraft/_classic_era_"
#   ./install.sh --no-flash      don't touch the deck's firmware
#   ./install.sh --flash         flash the firmware even if the deck already runs this version
#   ./install.sh --yes           accept the default answer to every question
#
# Steps: system packages -> permissions -> deck firmware (backup + flash) -> app + service -> WoW addon.
# Safe to run again to update.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
REPO="$PWD"

APP="$HOME/.local/share/localdeck"
CONF="$HOME/.config/localdeck"
UNIT_DIR="$HOME/.config/systemd/user"
BACKUP_DIR="$HOME/LocalDeck-backup"
FW_BIN="$REPO/firmware/prebuilt/localdeck-firmware.bin"
FW_VERSION="$(cat "$REPO/firmware/prebuilt/VERSION" 2>/dev/null || echo "?")"
ESPTOOL_VENV="$APP/esptool-venv"

WOW="" FLASH="ask" YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --wow) WOW="${2:?--wow needs a folder}"; shift ;;
        --no-flash) FLASH="no" ;;
        --flash) FLASH="force" ;;
        --yes|-y) YES=1 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1 (see --help)"; exit 1 ;;
    esac
    shift
done

bold=$'\e[1m' dim=$'\e[2m' red=$'\e[31m' green=$'\e[32m' yellow=$'\e[33m' off=$'\e[0m'
step() { echo; echo "${bold}== $*${off}"; }
ok()   { echo "   ${green}✓${off} $*"; }
warn() { echo "   ${yellow}!${off} $*"; }
fail() { echo "   ${red}✗ $*${off}"; exit 1; }
ask() {  # ask "question" Y|N  -> 0 for yes
    local def="$2" reply
    if [ "$YES" = 1 ]; then [ "$def" = Y ]; return; fi
    read -r -p "   $1 [$([ "$def" = Y ] && echo Y/n || echo y/N)] " reply || true
    reply="${reply:-$def}"
    [[ "$reply" =~ ^[Yy] ]]
}
RELOGIN=0

echo "${bold}LocalDeck for World of Warcraft - installer${off}"
echo "${dim}Repo: $REPO${off}"

# ------------------------------------------------------------------ 1. packages
step "1/5  System packages"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null \
    || fail "Python 3.11 or newer is needed (python3 --version)."
missing_py() { python3 -c 'import serial, evdev, PIL, venv' 2>/dev/null && return 1 || return 0; }
if missing_py; then
    if command -v dnf >/dev/null; then PKG="sudo dnf install -y python3-pyserial python3-evdev python3-pillow"
    elif command -v apt-get >/dev/null; then PKG="sudo apt-get install -y python3-serial python3-evdev python3-pil python3-venv"
    elif command -v pacman >/dev/null; then PKG="sudo pacman -S --needed python-pyserial python-evdev python-pillow"
    elif command -v zypper >/dev/null; then PKG="sudo zypper install -y python3-pyserial python3-evdev python3-Pillow"
    else PKG=""; fi
    warn "Missing Python packages (pyserial, evdev, Pillow)."
    if [ -n "$PKG" ] && ask "Install them now?  ($PKG)" Y; then
        $PKG
    fi
    missing_py && fail "Still missing - install pyserial, python-evdev and Pillow for python3, then run this again."
fi
ok "Python $(python3 -c 'import platform; print(platform.python_version())') with pyserial, evdev, Pillow"

# ------------------------------------------------------------------ 2. permissions
step "2/5  Permissions"
DECK_PORT() { ls /dev/serial/by-id/usb-Espressif_USB_JTAG_serial_debug_unit_*-if00 2>/dev/null | head -1 || true; }
# the group that owns USB serial ports: dialout on most distros, uucp on Arch
SERIAL_GROUP=""
if p="$(DECK_PORT)" && [ -n "$p" ]; then SERIAL_GROUP="$(stat -L -c %G "$p")"; fi
if [ -z "$SERIAL_GROUP" ] || [ "$SERIAL_GROUP" = root ]; then
    if getent group dialout >/dev/null; then SERIAL_GROUP=dialout; else SERIAL_GROUP=uucp; fi
fi
in_group() { getent group "$SERIAL_GROUP" | cut -d: -f4 | tr ',' '\n' | grep -qx "$USER"; }
if in_group; then
    ok "You're in the $SERIAL_GROUP group (deck USB port)"
else
    warn "You need to be in the $SERIAL_GROUP group to talk to the deck."
    if ask "Add $USER to $SERIAL_GROUP now? (sudo)" Y; then
        sudo usermod -aG "$SERIAL_GROUP" "$USER" && ok "Added" && RELOGIN=1
    fi
    in_group || fail "Not in the $SERIAL_GROUP group: sudo usermod -aG $SERIAL_GROUP $USER"
fi
# commands that use the serial port, even before a re-login picks up the group
as_serial() { if id -nG | tr ' ' '\n' | grep -qx "$SERIAL_GROUP"; then bash -c "$1"; else sg "$SERIAL_GROUP" -c "$1"; fi; }

UDEV_RULE=/etc/udev/rules.d/60-localdeck-uinput.rules
if [ -w /dev/uinput ]; then
    ok "/dev/uinput is writable (virtual keyboard)"
else
    warn "/dev/uinput isn't writable - the app needs it to send key presses to WoW."
    if ask "Add a udev rule giving the logged-in user access? (sudo)" Y; then
        echo 'KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"' | sudo tee "$UDEV_RULE" >/dev/null
        sudo udevadm control --reload && sudo udevadm trigger --name-match=uinput || true
        RELOGIN=1
        [ -w /dev/uinput ] && ok "Done" || warn "Added $UDEV_RULE - it takes effect after you log out and back in."
    fi
fi

# ------------------------------------------------------------------ 3. firmware
step "3/5  Deck firmware (bundled: $FW_VERSION)"
systemctl --user stop localdeck.service 2>/dev/null || true   # it holds the serial port

esptool() {
    if [ ! -x "$ESPTOOL_VENV/bin/esptool" ]; then
        echo "   ${dim}getting esptool (one-off, into $ESPTOOL_VENV)...${off}"
        python3 -m venv "$ESPTOOL_VENV"
        "$ESPTOOL_VENV/bin/pip" install -q --disable-pip-version-check "esptool>=5" >/dev/null
    fi
    as_serial "$(printf '%q ' "$ESPTOOL_VENV/bin/esptool" "$@")"
}

deck_version() {  # prints the firmware version, or nothing if it isn't LocalDeck firmware
    as_serial "python3 - '$1'" <<'PY' || true
import sys, time, serial
s = serial.Serial(sys.argv[1], 115200, timeout=0.1)   # opening the port resets the deck
end, buf, last = time.time() + 6, b"", 0
while time.time() < end:
    if time.time() - last > 0.5:
        s.write(b"?\n"); last = time.time()
    buf += s.read(256)
    for line in buf.split(b"\n"):
        if line.startswith(b"LD HELLO "):
            print(line.split()[-1].decode(errors="replace").strip()); sys.exit()
PY
}

flash_deck() {
    local port="$1"
    echo "   Flashing $FW_BIN ..."
    esptool --chip esp32c3 --port "$port" --baud 921600 write-flash 0x0 "$FW_BIN" | grep -E "Wrote|verified|Hard" | sed 's/^/   /' || true
    sleep 2
    local v; v="$(deck_version "$port")"
    [ "$v" = "$FW_VERSION" ] && ok "Deck is running LocalDeck firmware $v" || fail "Flashed, but the deck didn't answer. Unplug it, plug it back in and run this again."
}

if [ "$FLASH" = no ]; then
    ok "Skipped (--no-flash)"
elif [ ! -f "$FW_BIN" ]; then
    warn "No bundled firmware at $FW_BIN - build it with firmware/build-prebuilt.sh. Skipping."
else
    PORT="$(DECK_PORT)"
    while [ -z "$PORT" ]; do
        warn "No LocalDeck found. Plug it in with a USB data cable."
        if [ "$YES" = 1 ] || ! ask "Look again? (no = skip flashing)" Y; then break; fi
        sleep 1; PORT="$(DECK_PORT)"
    done
    if [ -n "$PORT" ]; then
        echo "   ${dim}checking the deck (it restarts when the port opens)...${off}"
        CUR="$(deck_version "$PORT")"
        if [ -n "$CUR" ]; then
            ok "Deck runs LocalDeck firmware $CUR"
            if [ "$FLASH" = force ] || [ "$CUR" != "$FW_VERSION" ]; then
                if ask "Flash firmware $FW_VERSION?" Y; then flash_deck "$PORT"; fi
            else
                ok "Up to date"
            fi
        else
            echo "   The deck is running other firmware (probably the stock LocalBytes / Home Assistant one)."
            echo "   It will be backed up in full first, so you can always put it back."
            if ask "Back up the stock firmware and flash LocalDeck firmware $FW_VERSION?" Y; then
                mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
                BK="$BACKUP_DIR/localdeck-stock-$(date +%Y%m%d-%H%M%S).bin"
                echo "   Backing up the whole 4 MB flash to $BK (about a minute)..."
                esptool --chip esp32c3 --port "$PORT" --baud 921600 read-flash 0 0x400000 "$BK" | grep -E "Read|bytes" | tail -1 | sed 's/^/   /' || true
                [ "$(stat -c %s "$BK" 2>/dev/null || echo 0)" = 4194304 ] || fail "Backup failed - not flashing."
                chmod 600 "$BK"; sha256sum "$BK" > "$BK.sha256"
                ok "Backup saved"
                warn "The backup contains your Wi-Fi name and password if the deck was on Wi-Fi. Keep it private."
                flash_deck "$PORT"
            else
                warn "Firmware not changed - the app needs the LocalDeck firmware to work."
            fi
        fi
    fi
fi

# ------------------------------------------------------------------ 4. app
step "4/5  Companion app"
mkdir -p "$APP" "$CONF" "$UNIT_DIR"
install -m 644 app/localdeck.py app/deckprint.py "$APP/"
ok "App in $APP"
if [ -f "$CONF/localdeck.toml" ]; then
    ok "Keeping your config $CONF/localdeck.toml"
else
    install -m 644 app/localdeck.example.toml "$CONF/localdeck.toml"
    ok "Config created: $CONF/localdeck.toml"
fi
sed "s/sg dialout/sg $SERIAL_GROUP/" app/localdeck.service > "$UNIT_DIR/localdeck.service"
systemctl --user daemon-reload
systemctl --user enable localdeck.service >/dev/null 2>&1
ok "Service installed (starts at login, sleeps until WoW runs)"

# ------------------------------------------------------------------ 5. addon
step "5/5  WoW addon"
if [ -z "$WOW" ]; then
    mapfile -t FOUND < <(python3 -c '
import sys; sys.path.insert(0, sys.argv[1])
import deckprint
for f in deckprint.wow_candidates(require_addon=False): print(f)' "$APP")
    if [ "${#FOUND[@]}" -eq 1 ]; then
        WOW="${FOUND[0]}"
    elif [ "${#FOUND[@]}" -gt 1 ]; then
        echo "   Found more than one World of Warcraft folder:"
        for i in "${!FOUND[@]}"; do echo "     $((i + 1))) ${FOUND[$i]}"; done
        if [ "$YES" = 1 ]; then WOW="${FOUND[0]}"; else
            read -r -p "   Which one? [1] " n || true; n="${n:-1}"
            WOW="${FOUND[$((n - 1))]:-${FOUND[0]}}"
        fi
    fi
fi
if [ -z "$WOW" ]; then
    warn "Couldn't find World of Warcraft. Run again with its folder:"
    echo "     ./install.sh --wow \"\$HOME/Games/battlenet/drive_c/Program Files (x86)/World of Warcraft/_classic_era_\""
else
    [ -d "$WOW/Interface" ] || fail "$WOW doesn't look like a WoW game folder (no Interface folder)."
    mkdir -p "$WOW/Interface/AddOns/LocalDeck"
    install -m 644 addon/LocalDeck/LocalDeck.lua addon/LocalDeck/LocalDeck.toc "$WOW/Interface/AddOns/LocalDeck/"
    ok "Addon in $WOW/Interface/AddOns/LocalDeck"
fi

systemctl --user restart localdeck.service
echo
echo "${bold}${green}All set.${off}"
echo "  • Start WoW: within a few seconds the deck plays a rainbow sweep and lights up."
echo "  • In game: drag spells onto the LocalDeck bar, then /reload. Settings: /ld"
echo "  • Watch the app:  journalctl --user -u localdeck -f"
[ "$RELOGIN" = 1 ] && echo "  ${yellow}• Log out and back in once so the new permissions apply everywhere.${off}"
exit 0
