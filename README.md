# wow-localdeck

Turn a **LocalBytes LocalDeck** (24-key ESP32-C3 macro pad) into a **World of Warcraft keypad**
with **cooldown lights** on Linux.

- Drag spells, items or macros onto a 6×4 in-game bar that mirrors the deck. Each deck key casts what's on its slot.
- Every key lights up in its spell's colour, goes **rainbow while on cooldown**, and flashes when it's ready again.
- Cooldowns come from the game itself (talents and patches included), and casts are confirmed through
  WoW's combat log, so a failed cast (out of range, no mana) doesn't light the key.
- Press a key again to cancel a targeting circle or turn tracking (Find Minerals…) off; ground spells
  like a sleeping bag drop straight at your mouse pointer.
- Everything is set up from an in-game settings page — light styles, per-key colours, keycap printing.
- **Print keycaps**: one button makes an A4 PDF of your bar's icons, sized for your keycaps.
- The PC app sleeps until WoW starts and lets the deck go dark when you quit.

> Not affiliated with LocalBytes or Blizzard. This replaces the deck's stock firmware
> (back it up first — see below). Every deck key press is one ordinary key press in the game:
> no automation, no screen reading.

<p align="center">
  <img src="docs/bar.png" width="400" alt="The LocalDeck bar in game: a 6x4 grid of spell icons laid out like the deck">
</p>

---

## How it works

```
 LocalDeck (custom firmware)          PC: localdeck.py (systemd user service)           WoW: LocalDeck addon
 ┌──────────────────────┐  USB serial ┌───────────────────────────────────────┐  key     ┌──────────────────────┐
 │ 24 keys  ──"P 7"────────────────▶ │ deck key 7 ─▶ virtual keyboard sends   │ combo   │ 6×4 secure action bar│
 │ 24 RGB LEDs ◀─"L 7 rainbow 1500"── │ Ctrl+Alt+Shift+F7 (uinput)             │ ──────▶ │ ALT-CTRL-SHIFT-F7 ─▶ │
 └──────────────────────┘             │                                       │          │ casts slot 7          │
                                      │ reads the addon's SavedVariables      │ ◀─────── │ saves layout, light  │
                                      │ (layout, cooldowns, light settings)   │ on /reload settings, cooldowns │
                                      │ tails Logs/WoWCombatLog*.txt          │ ◀─────── │ turns on combat log  │
                                      └───────────────────────────────────────┘          └──────────────────────┘
```

- **Firmware** (`firmware/`): scans the key matrix and drives the LEDs. It speaks a tiny line protocol over
  the ESP32-C3's built-in USB serial — no Wi-Fi, no Bluetooth. The C3 can't act as a USB keyboard, which is why
  the PC app exists.
- **Companion app** (`app/localdeck.py`): turns deck presses into **Ctrl+Alt+Shift + F1–F12 / 1–0, -, =**
  through a virtual keyboard, so the deck never duplicates a key on your real keyboard. It runs the light
  timers and handles keycap printing.
- **Addon** (`addon/LocalDeck`): the 6×4 bar, bound to those combos with override bindings, plus all the
  settings. Addons can't talk to other programs, so the addon passes things to the app through its
  SavedVariables file (which WoW writes on `/reload` and logout) — that's why some buttons do a quick reload.

### Deck key numbering

Keys are numbered left to right, top to bottom, and sent as:

| Deck row | Keys 1–6 send (with Ctrl+Alt+Shift) |
|---|---|
| Top    | F1 F2 F3 ] F5 F6 |
| 2nd    | F7 F8 F9 F10 F11 F12 |
| 3rd    | 1 2 3 4 5 6 |
| Bottom | 7 8 9 0 - = |

(F13–F24 would be the obvious choice, but they don't reach WoW under Wine/Proton on Wayland. Key 4 sends `]`
instead of F4 because Ctrl+Alt+Shift+F4 contains Alt+F4, which closes WoW.)

---

## Requirements

- A LocalBytes LocalDeck (ESP32-C3 version) and a USB-C **data** cable.
- Linux with systemd. Built on Fedora with KDE Plasma (Wayland); WoW via Battle.net under Proton/Wine.
- Python 3.11+. The installer fetches what else it needs (pyserial, python-evdev, Pillow, esptool).
- WoW: built and tested on a Classic-era client. For another game version, change `## Interface:` in
  `addon/LocalDeck/LocalDeck.toc` to your client's number (in game: `/dump select(4, GetBuildInfo())`).

---

## Install

Plug the deck in, then:

```bash
git clone https://github.com/finalbillybong/wow-localdeck.git
cd wow-localdeck
./install.sh
```

The installer asks before doing anything big, and walks through five steps:

1. **System packages**: installs pyserial, python-evdev and Pillow with your package manager
   (dnf, apt, pacman or zypper) if they're missing.
2. **Permissions**: adds you to the group that owns USB serial ports (`dialout`, or `uucp` on Arch), and
   adds a udev rule for `/dev/uinput` if you can't already use it. Both need `sudo`; log out and back in
   afterwards if it says so.
3. **Deck firmware**: checks what the deck is running.
   - **Stock firmware**: backs up the whole 4 MB flash to `~/LocalDeck-backup/` first, then flashes the
     LocalDeck firmware. If the backup fails, nothing is flashed.
   - **Older LocalDeck firmware**: offers to update it.
   - **Current**: leaves it alone.
4. **Companion app**: installs it to `~/.local/share/localdeck/`, creates `~/.config/localdeck/localdeck.toml`
   (an existing one is kept) and sets up the `localdeck` systemd user service.
5. **WoW addon**: finds World of Warcraft in the usual Wine, Proton, Lutris and Steam places and copies the
   addon into `Interface/AddOns/`.

Options:

| Option | Does |
|---|---|
| `--wow "PATH"` | use this WoW game-flavour folder, e.g. `".../World of Warcraft/_classic_era_"` |
| `--no-flash` | leave the deck's firmware alone |
| `--flash` | flash the firmware even if it's already current |
| `--yes` | accept the default answer to every question |

Run `./install.sh` again after `git pull` to update; it keeps your settings.

> ⚠️ The firmware backup contains your Wi-Fi name and password if the deck was ever set up on Wi-Fi.
> Keep it private; don't commit or share it.

### Going back to the stock firmware

```bash
~/.local/share/localdeck/esptool-venv/bin/esptool --chip esp32c3 \
  --port /dev/serial/by-id/usb-Espressif_USB_JTAG_serial_debug_unit_*-if00 \
  write-flash 0 ~/LocalDeck-backup/localdeck-stock-<date>.bin
```

Stop the app first (`systemctl --user disable --now localdeck`) so it isn't holding the port.

### Building the firmware yourself

The installer flashes the ready-built image in `firmware/prebuilt/`. To change the firmware, install
[PlatformIO](https://platformio.org/) and run `firmware/build-prebuilt.sh` (or `pio run -e localdeck -t upload`
inside `firmware/` to flash straight from source).

### First run in game

1. Start WoW. Within a few seconds the deck plays its rainbow sweep: the app is connected.
2. Log in. The **LocalDeck** bar appears (drag it by the blue strip on top).
3. **Drag spells, items or macros onto the bar.** Shift+drag takes them off. Clicking the bar never casts —
   only the deck does.
4. Type **`/reload`** so the layout is saved. The deck lights up to match.
5. Press a deck key: the spell casts and, if it has a cooldown, the key goes rainbow until it's ready.

Open the settings with **`/ld`**, from **Options → AddOns → LocalDeck**, or from the addons button by the minimap.

---

## Settings

### LocalDeck (main page)

<img src="docs/settings.png" width="600" alt="LocalDeck main settings page">

- **Show bar**: hide the bar once it's set up — the deck keys keep working.
- **Lock position**, **Show empty slots**, **Bar scale**, **Reset position**, **Clear all slots**.
- **Combat log for deck lights**: lets the app see which casts really happened, including ones from your keyboard.
- **Press again to cancel**: a second press of the same deck key cancels its targeting circle, or turns tracking such as Find Minerals back off. This works out of combat only.
- **Ground spells at the mouse pointer**: anything that asks you to click the ground, such as a sleeping bag, goes straight to where your mouse is pointing. The addon learns which ones need this the first time you use each one.
- **Keycaps**: set the **icon size** in mm and press **Print keycaps**. The app makes
  `~/Documents/LocalDeck/keycaps-<character>.pdf` (A4, 300 dpi, with cut marks and a 50 mm ruler to check
  the print scale) and opens it.

  <img src="docs/keycaps.png" width="480" alt="Part of a printed keycap sheet: spell icons in a 6x4 grid with cut marks and a 50 mm ruler">

### Deck lights

<img src="docs/lights.png" width="600" alt="Deck lights settings page with light styles, sliders and the per-key colour grid">

| Setting | Options |
|---|---|
| While on cooldown | Rainbow · Pulse · Blink · Dim · Off |
| Cooldown effect speed | 0.3 – 5 s |
| When ready | Spell colour · One colour (pick it) · Off |
| No-cooldown spells | Dim · Full · Off |
| Empty keys | Off · Dim white |
| Flash when ready | on/off + colour |
| Blip on key press | on/off |
| Brightness | 10 – 160 |
| Almost-ready warning | fast blink for the last 1–15 s of a cooldown |
| Key colours | per key: left click to pick a colour, right click for automatic |

Press **Apply to deck** after changing anything (it's a quick `/reload`, because that's when WoW hands
the settings to the app).

The automatic colour is the strongest colour in the spell's icon (the icon's frame is ignored). Many
icons share a palette — most Paladin spells are gold — so set your own colours where it helps.

---

## How cooldowns are worked out

For each key, the first of these that exists wins:

1. `[cooldown_override]` in `localdeck.toml` (by spell name);
2. the cooldown the game actually ran the last time you cast it (talents, gear and patches included);
3. the game's own base cooldown for the spell;
4. Wowhead's tooltip for the spell or item.

When you press a deck key the key lights straight away. If the combat log is on, the app then waits for the
cast to appear in it: a cast that never shows up (out of range, interrupted, no mana) puts the light back.
WoW writes the combat log in batches — sometimes 30–60 s apart — so a failed cast can stay lit until the
next batch. Casts from your keyboard or other bars light the deck key too.

If you press the same key again before the combat log confirms the first press, the app treats it as a
cancel (see **Press again to cancel**), and the light goes back to ready straight away. If the cast did happen,
the light turns back on when the combat log catches up.

---

## Configuration file

`~/.config/localdeck/localdeck.toml` — see [`app/localdeck.example.toml`](app/localdeck.example.toml).
Restart the app after editing it: `systemctl --user restart localdeck`.

- `[wow] folder`: set this if WoW isn't found automatically.
- `[deck] serial`: `"auto"`, or a `/dev/serial/by-id/...` path.
- `[deck] keys`: what each deck key sends (if you change these, change `KEYS`/`MOD` in the addon too).
- `[lights]`: defaults for everything on the Deck lights page.
- `[cooldown_override]`: force a cooldown in seconds by spell name.

---

## Troubleshooting

Watch what the app is doing:

```bash
journalctl --user -u localdeck -f
```

| Problem | Try |
|---|---|
| Deck stays dark with WoW running | The log should say `WoW started - waking up` and `Deck connected: firmware 1.2`. If it says `Deck not available`, check the cable and the dialout group. |
| `WoW folder: NOT FOUND` in the log | Set `[wow] folder` in `localdeck.toml`. |
| Keys light up but nothing casts | The app log should show `row 1 key 1 -> CTRL+ALT+SHIFT+F1 down` for each press. If it does, check nothing else on your desktop uses Ctrl+Alt+Shift combos. |
| Lights don't match the bar | `/reload` — the app only sees the bar when WoW saves it. |
| A cooldown is wrong | Cast the spell once and `/reload`; or add it to `[cooldown_override]`. |
| A ground spell says "out of range" | It drops where your mouse points: keep the pointer on the ground near you, not over the UI. Or turn off **Ground spells at the mouse pointer**. |
| A key's light stays on cooldown after a cast that didn't happen | It goes back to ready when the combat log catches up (up to a minute). Pressing the key again clears it straight away. |
| Key icon missing on the keycap sheet | Wowhead doesn't know every spell (new or client-specific ones). |

---

## Serial protocol

One line per message, 115200 baud. Keys are numbered 1–24 from the top left.

| Direction | Message | Meaning |
|---|---|---|
| deck → PC | `LD HELLO <version>` | on boot and in reply to `?` |
| deck → PC | `P <n>` / `R <n>` | key pressed / released |
| PC → deck | `?` | asks for `LD HELLO` |
| PC → deck | `L <n\|*> off` | light off |
| PC → deck | `L <n\|*> solid <rrggbb>` | steady colour |
| PC → deck | `L <n\|*> pulse <rrggbb> <ms>` | breathing |
| PC → deck | `L <n\|*> blink <rrggbb> <ms>` | on/off |
| PC → deck | `L <n\|*> rainbow <ms>` | colour cycle |
| PC → deck | `L <n\|*> flash <rrggbb> <ms>` | one-shot fade over the current effect |
| PC → deck | `B <0-255>` | brightness (capped at 160 for USB power) |
| PC → deck | `K <0\|1>` | white blip on key press |

Opening the serial port resets the ESP32-C3, so the deck replays its boot sweep each time the app connects.

---

## Repository layout

```
firmware/              PlatformIO project (ESP32-C3, Arduino, Adafruit NeoPixel)
firmware/prebuilt/     ready-built image flashed by install.sh (+ build-prebuilt.sh to rebuild it)
app/localdeck.py       companion app: keys -> virtual keyboard, lights, cooldowns, keycap requests
app/deckprint.py       keycap PDF maker (also works on its own: deckprint.py --size 14)
app/localdeck.example.toml
app/localdeck.service  systemd user service
addon/LocalDeck/       the WoW addon
install.sh             the installer
LICENSE
```

---

## Licence

[MIT](LICENSE). World of Warcraft is a trademark of Blizzard Entertainment; LocalDeck is a product of LocalBytes. Spell icons in printed keycap sheets are downloaded from Wowhead for your own use and are not part of this project.
