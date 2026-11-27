#!/usr/bin/python3
"""LocalDeck companion (custom firmware v1).

- Deck key presses arrive over USB serial ("P n" / "R n", n = 1..24 physical, top-left = 1).
- Each key is sent to the desktop as a Ctrl+Alt+Shift combo through a uinput virtual keyboard.
- Cooldown lights: the spell on each key comes from the LocalDeck WoW addon's saved layout,
  its cooldown from the game (or Wowhead). A key shows the 'cooling' effect when the spell is
  cast (deck press, confirmed by WoW's combat log; casts from the keyboard are picked up from
  the log too), then flashes and returns to its ready colour when the cooldown is over.
  While WoW isn't running the app sleeps: it lets go of the deck (which stays dark), removes
  its virtual keyboard and stops reading WoW's files, checking every few seconds for WoW.

Config: ~/.config/localdeck/localdeck.toml
"""
import colorsys, csv, datetime, json, math, re, subprocess, sys, threading, time, tomllib, urllib.request
from pathlib import Path

import serial
from evdev import UInput, ecodes

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deckprint   # Lua SavedVariables reader + Wowhead icon cache

CFG_PATH = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / ".config/localdeck/localdeck.toml"
CFG = tomllib.loads(CFG_PATH.read_text())
LIGHTS = CFG.get("lights", {})
OVERRIDES = {k.lower(): float(v) for k, v in CFG.get("cooldown_override", {}).items()}
CD_CACHE = Path.home() / ".cache/localdeck/cooldowns.json"
NKEYS, COLS = 24, 6
MIN_HOLD = 0.04
MOD_GAP = 0.008
MOD_ALIASES = {"CTRL": "LEFTCTRL", "ALT": "LEFTALT", "SHIFT": "LEFTSHIFT", "SUPER": "LEFTMETA"}
AWAKE = threading.Event()   # set while WoW is running; otherwise the app sleeps and leaves the deck alone
WOW_POLL = 5                # seconds between "is WoW running?" checks while asleep
GCD = 1.6   # cooldowns this short are just the global cooldown: ignore
CONFIRM_WAIT = float(LIGHTS.get("confirm_wait_s", 8))   # combat log reaches this long past a press with no cast = it failed
OFF_WHEN_CLOSED = bool(LIGHTS.get("off_when_wow_closed", True))


def log(*a):
    print(*a, flush=True)


# ---------------------------------------------------------------- deck connection
class Deck:
    def __init__(self, port):
        self.port, self.s, self.lock = port, None, threading.Lock()

    def open(self):
        port = self.port
        if port in ("", "auto"):                 # the deck's ESP32-C3 USB serial
            ports = sorted(Path("/dev/serial/by-id").glob("usb-Espressif_USB_JTAG_serial_debug_unit_*"))
            if not ports:
                raise serial.SerialException("no LocalDeck plugged in")
            port = str(ports[0])
        s = serial.Serial(port, 115200, timeout=0.05)
        self.s = s

    def close(self):
        with self.lock:
            if self.s:
                try:
                    self.s.close()
                except Exception:
                    pass
            self.s = None

    def send(self, line):
        with self.lock:
            if self.s:
                try:
                    self.s.write((line + "\n").encode())
                    self.s.flush()
                    time.sleep(0.003)   # pace commands so the deck's USB buffer never overflows
                except (serial.SerialException, OSError):
                    pass


# ---------------------------------------------------------------- WoW layout + cooldowns
def latest_layout():
    if not deckprint.WOW:
        return None, {}, {}
    files = sorted(deckprint.WOW.glob("WTF/Account/*/*/*/SavedVariables/LocalDeck.lua"),
                   key=lambda p: p.stat().st_mtime, reverse=True)
    if not files:
        return None, {}, {}
    db = deckprint.lua_tables(files[0].read_text(encoding="utf-8")).get("LocalDeckCharDB", {})
    return files[0], db.get("slots", {}), db


def wow_running():
    for d in Path("/proc").iterdir():
        if d.name.isdigit():
            try:
                if (d / "comm").read_text().strip().lower() in ("wow.exe", "wowclassic.exe"):
                    return True
            except OSError:
                pass
    return False


PRINT_DONE = Path.home() / ".cache/localdeck/print_done.json"
OUT_DIR = Path.home() / "Documents/LocalDeck"


def handle_print_request(char_path, chardb):
    """The addon's 'Print keycaps' button: make the PDF and open it."""
    req = chardb.get("printRequest")             # WoW's time() when the button was pressed
    if not isinstance(req, (int, float)) or not char_path or abs(time.time() - req) > 600:
        return                                    # none, or an old one: never print by surprise
    try:
        done = json.loads(PRINT_DONE.read_text())
    except Exception:
        done = {}
    key = str(char_path)
    if done.get(key) == req:
        return
    done[key] = req
    PRINT_DONE.parent.mkdir(parents=True, exist_ok=True)
    PRINT_DONE.write_text(json.dumps(done, indent=1))
    char = char_path.parent.parent.name
    try:
        acc = deckprint.lua_tables((char_path.parents[3] / "SavedVariables" / "LocalDeck.lua")
                                   .read_text(encoding="utf-8")).get("LocalDeckDB", {})
    except OSError:
        acc = {}
    size, gap = float(acc.get("keycapSize") or 14), float(acc.get("keycapGap") or 4)
    out = OUT_DIR / f"keycaps-{char}.pdf"

    def run():
        log(f"Printing keycaps for {char} ({size:g} mm)...")
        r = subprocess.run([sys.executable, str(Path(__file__).resolve().parent / "deckprint.py"),
                            "--char", char, "--size", str(size), "--gap", str(gap), "--out", str(out)],
                           capture_output=True, text=True, timeout=300)
        for line in (r.stdout + r.stderr).splitlines():
            log("   " + line)
        if r.returncode == 0 and out.exists():
            log(f"   saved {out}")
            subprocess.Popen(["xdg-open", str(out)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    threading.Thread(target=run, daemon=True).start()


def account_lights(char_path):
    """Deck light settings saved by the addon (account-wide LocalDeckDB.lights), if any."""
    if not char_path:
        return {}, None
    acc = char_path.parents[3] / "SavedVariables" / "LocalDeck.lua"
    try:
        db = deckprint.lua_tables(acc.read_text(encoding="utf-8")).get("LocalDeckDB", {})
        lights = {k: v for k, v in (db.get("lights") or {}).items()
                  if isinstance(k, str) and not k.startswith("_") and k != "flash_colour"}
        return lights, acc.stat().st_mtime
    except OSError:
        return {}, None


def _load_cd_cache():
    try:
        return json.loads(CD_CACHE.read_text())
    except Exception:
        return {}


CD_RE = re.compile(r"(\d+(?:\.\d+)?)\s*(sec|min|hour|hr)s?\.?\s*cooldown", re.I)


def wowhead_cooldown(kind, sid, cache):
    key = f"{kind}-{sid}"
    if key in cache:
        return cache[key]
    secs = 0.0
    try:
        url = f"https://nether.wowhead.com/classic/tooltip/{kind}/{sid}"
        info = json.load(urllib.request.urlopen(urllib.request.Request(url, headers=deckprint.UA), timeout=15))
        text = re.sub(r"<[^>]+>", " ", info.get("tooltip", ""))
        m = CD_RE.search(text)
        if m:
            n, unit = float(m.group(1)), m.group(2).lower()
            secs = n * {"sec": 1, "min": 60, "hour": 3600, "hr": 3600}[unit]
    except Exception as e:
        log(f"  (couldn't look up cooldown for {kind} {sid}: {e})")
        return 0.0   # don't cache failures
    cache[key] = secs
    CD_CACHE.parent.mkdir(parents=True, exist_ok=True)
    CD_CACHE.write_text(json.dumps(cache, indent=1))
    return secs


def icon_colour(slot):
    """The icon's most common strong colour, as hex (frame and edge glow ignored)."""
    try:
        img = deckprint.icon_image(slot)
        if img is None:
            return "ffffff"
        w, h = img.size
        m = int(w * 0.14)
        px = img.crop((m, m, w - m, h - m)).resize((28, 28)).tobytes()
        NB = 36
        bins, pts = [0.0] * NB, []
        for r, g, b in zip(px[0::3], px[1::3], px[2::3]):
            hh, sat, val = colorsys.rgb_to_hsv(r / 255, g / 255, b / 255)
            if sat < 0.30 or val < 0.25:
                continue                      # greys and shadows say nothing about colour
            wt = sat * sat * val
            pts.append((hh, wt)); bins[int(hh * NB) % NB] += wt
        if sum(bins) < 0.5:
            return "ffffff"                   # a grey icon: white light
        smooth = [bins[i - 1] * 0.5 + bins[i] + bins[(i + 1) % NB] * 0.5 for i in range(NB)]
        peak = max(range(NB), key=lambda i: smooth[i])
        cx = cy = 0.0
        for hh, wt in pts:                    # average hue around the peak (hue wraps round)
            if abs((hh * NB - peak - 0.5 + NB / 2) % NB - NB / 2) <= 1.5:
                cx += wt * math.cos(hh * 2 * math.pi); cy += wt * math.sin(hh * 2 * math.pi)
        r, g, b = colorsys.hsv_to_rgb((math.atan2(cy, cx) / (2 * math.pi)) % 1, 1.0, 1.0)
        return f"{int(r * 255):02x}{int(g * 255):02x}{int(b * 255):02x}"
    except Exception:
        return "ffffff"


def scale_hex(h, f):
    return "".join(f"{int(int(h[i:i+2], 16) * f):02x}" for i in (0, 2, 4))


# ---------------------------------------------------------------- WoW combat log
CLOG_RE = re.compile(r"^(\d+)/(\d+)(?:/(\d+))?\s+(\d+):(\d+):(\d+)\.(\d+)\S*\s+(.*)$")


class CombatLog:
    """Follows the newest Logs/WoWCombatLog*.txt and reports the player's successful casts."""

    def __init__(self, on_cast):
        self.on_cast = on_cast
        self.path = None
        self.f = None
        self.buf = ""
        self.last_write = 0.0      # wall time the log last grew
        self.reached = 0.0         # timestamp (epoch) of the newest line read: WoW writes in batches
        threading.Thread(target=self._run, daemon=True).start()

    def live(self):
        return self.f is not None and time.time() - self.last_write < 1800

    def _newest(self):
        if not deckprint.WOW:
            return None
        files = list((deckprint.WOW / "Logs").glob("WoWCombatLog*.txt"))
        return max(files, key=lambda p: p.stat().st_mtime) if files else None

    def _run(self):
        first = True
        while True:
            if not AWAKE.is_set():
                if self.f:
                    self.f.close()
                self.path, self.f, self.buf, first = None, None, "", True
                time.sleep(1)
                continue
            try:
                newest = self._newest()
                if newest and newest != self.path:
                    if self.f:
                        self.f.close()
                    self.path, self.f, self.buf = newest, open(newest, encoding="utf-8", errors="replace"), ""
                    if first:
                        self.f.seek(0, 2)   # app just started: skip old history
                    log(f"Reading combat log {newest.name}")
                    self.last_write = newest.stat().st_mtime
                first = False
                if self.f:
                    chunk = self.f.read()
                    if chunk:
                        self.last_write = time.time()
                        self.buf += chunk
                        *lines, self.buf = self.buf.split("\n")
                        for line in lines:
                            self._line(line)
                        if lines:
                            ts = self._stamp(lines[-1])
                            if ts:
                                self.reached = max(self.reached, ts)
            except Exception as e:
                log(f"  (combat log: {e})")
                self.path, self.f = None, None
            time.sleep(0.2)

    @staticmethod
    def _stamp(line):
        m = CLOG_RE.match(line.strip())
        if not m:
            return None
        mon, day, year, hh, mm, ss, frac, _ = m.groups()
        try:
            return datetime.datetime(int(year) if year else datetime.datetime.now().year, int(mon), int(day),
                                     int(hh), int(mm), int(ss), int(frac.ljust(6, "0")[:6])).timestamp()
        except ValueError:
            return None

    def _line(self, line):
        if "SPELL_CAST_SUCCESS" not in line:
            return
        m = CLOG_RE.match(line.strip())
        if not m:
            return
        mon, day, year, hh, mm, ss, frac, rest = m.groups()
        f = next(csv.reader([rest]))
        if len(f) < 11 or f[0] != "SPELL_CAST_SUCCESS":
            return
        try:
            flags = int(f[3], 16)
        except ValueError:
            return
        if not (flags & 0x1 and flags & 0x400):      # cast by me, a player (not my pet)
            return
        now = datetime.datetime.now()
        try:
            ts = datetime.datetime(int(year) if year else now.year, int(mon), int(day),
                                   int(hh), int(mm), int(ss), int(frac.ljust(6, "0")[:6]))
        except ValueError:
            return
        age = (now - ts).total_seconds()
        if -60 < age < 3600:
            self.on_cast(f[10], max(0.0, age))


# ---------------------------------------------------------------- lights state machine
class Lights:
    def __init__(self, deck):
        self.deck, self.lock = deck, threading.Lock()
        self.slots = {}         # phys 1..24 -> dict(name, cd, colour)
        self.until = {}         # phys -> monotonic end time
        self.src_mtime = None
        self.cfg = dict(LIGHTS)
        self.warned = set()     # keys already showing the "almost ready" warning
        self.pending = {}       # phys -> monotonic deadline for the combat log to confirm the cast
        self.wow_was_running = False
        self.clog = CombatLog(self.cast)
        threading.Thread(target=self._tick, daemon=True).start()

    def load_layout(self, force=False):
        path, slots, chardb = latest_layout()
        ingame, acc_mtime = account_lights(path)
        mtime = (path.stat().st_mtime if path else None, acc_mtime)
        if not force and mtime == self.src_mtime:
            return
        self.src_mtime = mtime
        handle_print_request(path, chardb)
        self.cfg = {**LIGHTS, **ingame}       # addon settings win over the config file
        cache = _load_cd_cache()
        new = {}
        for idx, slot in slots.items():
            if not isinstance(idx, int) or not 1 <= idx <= NKEYS or not isinstance(slot, dict):
                continue          # empty keys mid-bar are saved as nil
            name = slot.get("name") or "?"
            # best source first: your override, the cooldown WoW actually ran
            # (talents/gear), the game's own base cooldown, then Wowhead
            cd, src = OVERRIDES.get(name.lower()), "override"
            if cd is None and slot.get("seenCd") is not None:
                cd, src = slot["seenCd"], "seen in game"
            if cd is None and slot.get("baseCd") is not None:
                cd, src = slot["baseCd"], "game"
            if cd is None and slot.get("kind") in ("spell", "item"):
                cd, src = wowhead_cooldown(slot["kind"], slot["id"], cache), "wowhead"
            custom = slot.get("colour")
            colour = custom if isinstance(custom, str) and re.fullmatch(r"[0-9a-fA-F]{6}", custom) else icon_colour(slot)
            kind = slot.get("kind")
            logname = name if kind == "spell" else slot.get("useSpell") if kind == "item" else None
            new[idx] = {"name": name, "cd": float(cd or 0), "colour": colour.lower(), "custom": bool(custom),
                        "logname": logname.lower() if isinstance(logname, str) else None,
                        "src": src if cd is not None else "-"}
        with self.lock:
            # keep running timers only where the key still holds the same thing
            same = {k for k in new if k in self.slots and self.slots[k]["name"] == new[k]["name"]}
            self.slots = new
            self.until = {k: v for k, v in self.until.items() if k in same}
            self.pending = {k: v for k, v in self.pending.items() if k in same}
            self.warned &= same
        who = path.parent.parent.name if path else "nobody"
        log(f"Layout loaded for {who}:")
        for k in sorted(new):
            s = new[k]
            r, c = divmod(k - 1, COLS)
            log(f"   row {r+1} key {c+1}: {s['name']:<24} cooldown {s['cd']:>6.0f}s ({s['src']})  colour #{s['colour']}"
                + (" (yours)" if s["custom"] else ""))
        if ingame:
            log("   light settings from the addon: " + ", ".join(f"{k}={v}" for k, v in sorted(ingame.items())))
        self.push_all()

    def _ready_colour(self, k):
        """What key k shows when ready, as hex."""
        c, s = self.cfg, self.slots.get(k)
        if not s:
            return c.get("empty", "000000")
        ready = c.get("ready", "icon")
        if ready == "off":
            return "000000"
        colour = s["colour"]
        if not s["custom"] and ready not in ("icon", "fixed") and re.fullmatch(r"[0-9a-fA-F]{6}", str(ready)):
            colour = ready                                   # old config: ready = "rrggbb"
        elif not s["custom"] and ready == "fixed":
            colour = c.get("ready_colour", "00ff00")
        if s["cd"] <= GCD:                                  # nothing to wait for
            nocd = c.get("no_cooldown", "dim")
            if nocd == "off":
                return "000000"
            if nocd == "dim":
                return scale_hex(colour, float(c.get("no_cooldown_dim", 0.35)))
        return colour

    def _ready_cmd(self, k):
        return f"L {k} solid {self._ready_colour(k)}"

    def _cooling_cmd(self, k):
        mode, ms = self.cfg.get("cooling", "rainbow"), int(self.cfg.get("cooling_speed_ms", 1500))
        colour = self.slots[k]["colour"] if self.slots.get(k) else "ffffff"
        if mode == "rainbow":
            return f"L {k} rainbow {ms}"
        if mode in ("pulse", "blink"):
            return f"L {k} {mode} {colour} {ms}"
        if mode == "dim":
            return f"L {k} solid {scale_hex(colour, 0.12)}"
        return f"L {k} off"

    def _warn_cmd(self, k):
        colour = self.slots[k]["colour"] if self.slots.get(k) else "ffffff"
        return f"L {k} blink {colour} 300"

    def _in_warning(self, k, now):
        warn = float(self.cfg.get("warn_secs", 0) or 0)
        return warn > 0 and k not in self.pending and 0 < self.until.get(k, 0) - now <= warn

    def _key_cmd(self, k, now):
        if self.until.get(k, 0) <= now:
            return self._ready_cmd(k)
        return self._warn_cmd(k) if self._in_warning(k, now) else self._cooling_cmd(k)

    def _start(self, k, end):
        self.until[k] = end
        self.warned.discard(k)

    def push_all(self):
        c = self.cfg
        self.deck.send(f"B {int(c.get('brightness', 90))}")
        self.deck.send(f"K {1 if c.get('press_blip', True) else 0}")
        if OFF_WHEN_CLOSED and not self.wow_was_running:
            self.deck.send("L * off")
            return
        now = time.monotonic()
        with self.lock:
            for k in range(1, NKEYS + 1):
                self.deck.send(self._key_cmd(k, now))

    def pressed(self, k):
        with self.lock:
            s = self.slots.get(k)
            if not s or s["cd"] <= GCD:
                return
            if k in self.pending:
                # pressed again before the combat log confirmed the first one: that's the
                # addon's "press again to cancel" (targeting circle). Back to ready; if the
                # cast did happen after all, the combat log starts the timer when it shows up.
                del self.pending[k]
                self.until.pop(k, None)
                self.warned.discard(k)
                self.deck.send(self._ready_cmd(k))
                cancelled = s["name"]
            elif self.until.get(k, 0) > time.monotonic():
                return   # already cooling: key still goes to the game, timer not restarted
            else:
                cancelled = None
        if cancelled:
            log(f"  pressed again - {cancelled} cancelled, light back to ready")
            return
        with self.lock:
            self._start(k, time.monotonic() + s["cd"])
            if self.clog.live() and s.get("logname"):
                self.pending[k] = time.time()          # confirmed or refuted once the log gets past this
            self.deck.send(self._cooling_cmd(k))
        log(f"  cooldown started: {s['name']} ({s['cd']:.0f}s)" + (" - waiting for combat log" if k in self.pending else ""))

    def cast(self, name, age):
        """The combat log says we cast this spell `age` seconds ago."""
        name = name.lower()
        with self.lock:
            keys = [k for k, s in self.slots.items() if s.get("logname") == name and s["cd"] > GCD]
            for k in keys:
                was_cooling = self.until.get(k, 0) > time.monotonic() and k not in self.pending
                self.pending.pop(k, None)
                if was_cooling or self.slots[k]["cd"] - age <= 0:
                    continue
                self._start(k, time.monotonic() + self.slots[k]["cd"] - age)
                self.deck.send(self._key_cmd(k, time.monotonic()))
        for k in keys:
            log(f"  cast confirmed by combat log: {self.slots[k]['name']}")

    def _tick(self):
        last_check = 0
        while True:
            time.sleep(0.1)
            if not AWAKE.is_set():
                time.sleep(0.9)
                continue
            now = time.monotonic()
            with self.lock:
                done = [k for k, t in self.until.items() if t <= now]
                for k in done:
                    del self.until[k]
                    self.warned.discard(k)
                    self.deck.send(self._ready_cmd(k))
                    flash = str(self.cfg.get("ready_flash", "ffffff"))
                    if re.fullmatch(r"[0-9a-fA-F]{6}", flash):
                        self.deck.send(f"L {k} flash {flash} 600")
                for k, t in self.until.items():     # last few seconds: fast blink
                    if k not in self.warned and self._in_warning(k, now):
                        self.warned.add(k)
                        self.deck.send(self._warn_cmd(k))
                reached = self.clog.reached
                failed = [k for k, t in self.pending.items() if reached > t + CONFIRM_WAIT]
                for k in [k for k, t in self.pending.items() if time.time() - t > 900]:
                    del self.pending[k]          # log went quiet: trust the press
                for k in failed:
                    del self.pending[k]
                    self.until.pop(k, None)
                    self.deck.send(self._ready_cmd(k))
            for k in done:
                log(f"  READY: {self.slots.get(k, {}).get('name', k)}")
            for k in failed:
                log(f"  no cast in combat log - {self.slots.get(k, {}).get('name', k)} didn't happen, light back to ready")
            if now - last_check > 2:          # pick up a WoW /reload
                last_check = now
                try:
                    self.load_layout()
                except Exception as e:
                    self.src_mtime = None     # try again next time round
                    log(f"  (layout reload failed: {e})")


# ---------------------------------------------------------------- main
def main():
    keymap = {}
    for r, row in enumerate(CFG["deck"]["keys"]):
        for c, name in enumerate(row):
            codes = []
            for part in name.upper().split("+"):
                code = getattr(ecodes, "KEY_" + MOD_ALIASES.get(part, part), None)
                if code is None:
                    sys.exit(f"Unknown key name '{part}' in '{name}'")
                codes.append(code)
            keymap[r * COLS + c + 1] = (name.upper(), codes[:-1], codes[-1])

    ui = None
    mod_count, held, pressed_at = {}, set(), {}

    class WowClosed(Exception):
        pass

    def send_key(k, down):
        _, mods, key = keymap[k]
        if down:
            for m in mods:
                mod_count[m] = mod_count.get(m, 0) + 1
                if mod_count[m] == 1:
                    ui.write(ecodes.EV_KEY, m, 1)
            ui.syn(); time.sleep(MOD_GAP)
            ui.write(ecodes.EV_KEY, key, 1); ui.syn()
        else:
            ui.write(ecodes.EV_KEY, key, 0); ui.syn(); time.sleep(MOD_GAP)
            for m in mods:
                mod_count[m] -= 1
                if mod_count[m] == 0:
                    ui.write(ecodes.EV_KEY, m, 0)
            ui.syn()

    def release_all():
        if ui:
            for k in list(held):
                send_key(k, False)
        held.clear(); mod_count.clear()

    deck = Deck(CFG["deck"]["serial"])
    lights = Lights(deck)
    log("LocalDeck companion running (custom firmware). Sleeps until WoW starts. Ctrl+C to quit.")
    log(f"WoW folder: {deckprint.WOW or 'NOT FOUND - set [wow] folder in ' + str(CFG_PATH)}")

    def go_to_sleep():
        nonlocal ui
        AWAKE.clear()
        release_all()
        with lights.lock:
            lights.until.clear(); lights.pending.clear(); lights.warned.clear()
        lights.wow_was_running = False
        deck.send("L * off")
        deck.close()
        if ui:
            ui.close(); ui = None

    try:
        while True:
            if not wow_running():
                if AWAKE.is_set():
                    log("WoW closed - deck off, sleeping")
                    go_to_sleep()
                time.sleep(WOW_POLL)
                continue
            if not AWAKE.is_set():
                # WoW may have been patched: look every cooldown up again
                log("WoW started - waking up")
                CD_CACHE.unlink(missing_ok=True)
                lights.src_mtime = None
                lights.wow_was_running = True
                ui = UInput({ecodes.EV_KEY: sorted({x for _, m, k in keymap.values() for x in m + [k]})}, name="LocalDeck")
                AWAKE.set()
            try:
                deck.open()
                deck.send("?")
                hello = False
                tries = 0
                t0 = time.monotonic()
                buf = b""
                last_wow = time.monotonic()
                while True:
                    if time.monotonic() - last_wow > 2:
                        last_wow = time.monotonic()
                        if not wow_running():
                            raise WowClosed
                    buf += deck.s.read(deck.s.in_waiting or 1)
                    if not hello and time.monotonic() - t0 > 1:
                        deck.send("?"); t0 = time.monotonic(); tries += 1
                        if tries == 10:
                            log("  (no reply from deck after 10s - is the custom firmware flashed?)")
                    *lines, buf = buf.split(b"\n")
                    for raw in lines:
                        line = raw.decode(errors="replace").strip()
                        if line.startswith("LD HELLO"):
                            log(f"Deck connected: firmware {line.split()[-1]}")
                            hello = True
                            lights.load_layout(force=True)
                            continue
                        m = re.fullmatch(r"([PR]) (\d+)", line)
                        if not m or not 1 <= int(m.group(2)) <= NKEYS:
                            continue
                        k, down = int(m.group(2)), m.group(1) == "P"
                        if down == (k in held):
                            continue
                        if down:
                            held.add(k); pressed_at[k] = time.monotonic()
                            send_key(k, True)
                            lights.pressed(k)
                        else:
                            wait = MIN_HOLD - (time.monotonic() - pressed_at.get(k, 0))
                            if wait > 0:
                                time.sleep(wait)
                            held.discard(k)
                            send_key(k, False)
                        r, c = divmod(k - 1, COLS)
                        log(f"row {r+1} key {c+1}  ->  {keymap[k][0]:<22} {'down' if down else 'up'}")
            except WowClosed:
                log("WoW closed - deck off, sleeping")
                go_to_sleep()
            except (serial.SerialException, OSError) as e:
                log(f"Deck not available ({e}); retrying in 2s")
                release_all()
                deck.close()
                time.sleep(2)
    except KeyboardInterrupt:
        pass
    finally:
        go_to_sleep()
        log("bye")


if __name__ == "__main__":
    main()
