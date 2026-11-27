#!/usr/bin/env bash
# Install (or update) the LocalDeck companion app, its systemd user service and the WoW addon.
#   ./install.sh                      find World of Warcraft automatically
#   ./install.sh "/path/to/World of Warcraft/_classic_era_"
set -euo pipefail
cd "$(dirname "$0")"

APP="$HOME/.local/share/localdeck"
CONF="$HOME/.config/localdeck"
UNIT="$HOME/.config/systemd/user"

echo "== Checking Python packages"
if ! python3 -c 'import serial, evdev, PIL, tomllib' 2>/dev/null; then
    echo "Missing packages. Install them first, e.g.:"
    echo "  Fedora:        sudo dnf install python3-pyserial python3-evdev python3-pillow"
    echo "  Debian/Ubuntu: sudo apt install python3-serial python3-evdev python3-pil"
    echo "  Arch:          sudo pacman -S python-pyserial python-evdev python-pillow"
    echo "(Python 3.11 or newer is needed.)"
    exit 1
fi

echo "== Installing the app to $APP"
mkdir -p "$APP" "$CONF" "$UNIT"
install -m 644 app/localdeck.py app/deckprint.py "$APP/"
if [ -f "$CONF/localdeck.toml" ]; then
    echo "   keeping your existing $CONF/localdeck.toml"
else
    install -m 644 app/localdeck.example.toml "$CONF/localdeck.toml"
fi
install -m 644 app/localdeck.service "$UNIT/"

echo "== Installing the WoW addon"
WOW="${1:-}"
if [ -z "$WOW" ]; then
    mapfile -t FOUND < <(python3 -c '
import sys; sys.path.insert(0, "'"$APP"'")
import deckprint
for f in deckprint.wow_candidates(require_addon=False): print(f)')
    if [ "${#FOUND[@]}" -eq 0 ]; then
        echo "   Couldn't find World of Warcraft. Run again with its folder, e.g."
        echo "   ./install.sh \"\$HOME/Games/battlenet/drive_c/Program Files (x86)/World of Warcraft/_classic_era_\""
        exit 1
    elif [ "${#FOUND[@]}" -gt 1 ]; then
        echo "   Found more than one WoW folder - run again with the one you want:"
        printf '     ./install.sh "%s"\n' "${FOUND[@]}"
        exit 1
    fi
    WOW="${FOUND[0]}"
fi
mkdir -p "$WOW/Interface/AddOns/LocalDeck"
install -m 644 addon/LocalDeck/LocalDeck.lua addon/LocalDeck/LocalDeck.toc "$WOW/Interface/AddOns/LocalDeck/"
echo "   $WOW/Interface/AddOns/LocalDeck"

echo "== Starting the service"
systemctl --user daemon-reload
systemctl --user enable localdeck.service >/dev/null
systemctl --user restart localdeck.service

echo "== Checks"
ok=1
if ! id -nG | tr ' ' '\n' | grep -qx dialout && ! getent group dialout | grep -qw "$USER"; then
    echo "   ! You're not in the dialout group (needed for the deck's USB port):"
    echo "       sudo usermod -aG dialout $USER     then log out and back in"
    ok=0
fi
if [ ! -w /dev/uinput ]; then
    echo "   ! /dev/uinput isn't writable (needed to send key presses). See README > Permissions."
    ok=0
fi
[ "$ok" = 1 ] && echo "   all good"
echo
echo "Done. Start WoW and the deck lights up. Watch the app with:  journalctl --user -u localdeck -f"
