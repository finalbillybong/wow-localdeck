#!/usr/bin/python3
"""Make a printable keycap sheet (PDF) from the LocalDeck WoW addon's saved layout.

Usage: deckprint.py [--char NAME] [--size MM] [--gap MM] [--out FILE]
  --size  printed icon size in mm (default 14) - measure your keycap's printable area
  --gap   space between icons in mm (default 4)

Reads WTF/Account/*/<realm>/<char>/SavedVariables/LocalDeck.lua (written on /reload or logout).
Icons come from Wowhead by spell/item ID and are cached in ~/.cache/localdeck/icons/.
"""
import argparse, json, re, sys, tomllib, urllib.request
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

CONFIG = Path.home() / ".config/localdeck/localdeck.toml"
WOW_SUB = "drive_c/Program Files (x86)/World of Warcraft"


def wow_candidates(require_addon=True):
    """WoW game-flavour folders (e.g. .../World of Warcraft/_classic_era_) in the usual
    Wine / Proton / Lutris / Steam places, most recently played first."""
    home = Path.home()
    roots = [home, home / "Games", home / ".local/share/lutris", Path("/games"),
             home / ".local/share/Steam/steamapps/compatdata", home / ".steam/steam/steamapps/compatdata",
             home / ".var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/compatdata"]
    found = {}
    for root in roots:
        for pat in (".wine/" + WOW_SUB, "*/" + WOW_SUB, "*/pfx/" + WOW_SUB, "*/*/" + WOW_SUB, "*/*/pfx/" + WOW_SUB):
            try:
                for wow in root.glob(pat):
                    for f in wow.glob("_*_"):
                        if (f / "Interface").is_dir() and (not require_addon or (f / "Interface/AddOns/LocalDeck").is_dir()):
                            found.setdefault(f.resolve(), f)
            except OSError:
                pass

    def last_played(f):
        try:
            return (f / "WTF").stat().st_mtime
        except OSError:
            return 0
    return sorted(found.values(), key=last_played, reverse=True)


def find_wow():
    """The WoW folder with the addon: [wow] folder in localdeck.toml, or found automatically."""
    try:
        folder = tomllib.loads(CONFIG.read_text()).get("wow", {}).get("folder")
        if folder:
            return Path(folder).expanduser()
    except (OSError, tomllib.TOMLDecodeError):
        pass
    c = wow_candidates()
    return c[0] if c else None


WOW = find_wow()
HERE = Path(__file__).resolve().parent
CACHE = Path.home() / ".cache/localdeck/icons"
DPI = 300
ROWS, COLS = 4, 6
A4_MM = (210, 297)
UA = {"User-Agent": "Mozilla/5.0 (LocalDeck keycap printer)"}


def mm(v):
    return round(v / 25.4 * DPI)


# ------------------------------------------------------------ tiny Lua table reader
TOKEN = re.compile(r'\s*(?:(\[)|(\])|(\{)|(\})|(=)|(,)|("(?:[^"\\]|\\.)*")|(-?\d+(?:\.\d+)?)|(true|false|nil)|([A-Za-z_]\w*))')


def lua_tables(text):
    """Parse 'Name = { ... }' assignments as written by WoW SavedVariables."""
    text = re.sub(r"--[^\n]*", "", text)
    toks, pos = [], 0
    while pos < len(text):
        if text[pos:].strip() == "":
            break
        m = TOKEN.match(text, pos)
        if not m:
            raise ValueError(f"can't parse near: {text[pos:pos+40]!r}")
        toks.append(next((i, g) for i, g in enumerate(m.groups()) if g is not None))
        pos = m.end()
    i = 0

    def value():
        nonlocal i
        kind, v = toks[i]; i += 1
        if kind == 6: return json.loads(v)
        if kind == 7: return float(v) if "." in v else int(v)
        if kind == 8: return {"true": True, "false": False, "nil": None}[v]
        if kind == 2: return table()
        raise ValueError(f"unexpected token {v!r}")

    def table():
        nonlocal i
        out, n = {}, 1
        while toks[i][0] != 3:
            if toks[i][0] == 0:            # [key] = value
                i += 1; k = value(); i += 2  # skip ] =
                out[k] = value()
            else:                           # implicit array entry
                out[n] = value(); n += 1
            if toks[i][0] == 5: i += 1
        i += 1
        return out

    result = {}
    while i < len(toks):
        name = toks[i][1]; i += 2           # Name =
        result[name] = value()
    return result


# ------------------------------------------------------------ icons
def icon_name(kind, sid, file_id=None):
    """Wowhead's icon name for a spell/item. Spells new to this client aren't in Wowhead's
    Classic database, so fall back to the icon's file ID as saved by the addon."""
    try:
        url = f"https://nether.wowhead.com/classic/tooltip/{kind}/{sid}"
        return json.load(urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=15))["icon"]
    except Exception:
        if not isinstance(file_id, int):
            raise
    # wowhead.com/icon=<file id> redirects to /icon=<file id>/<icon-name>
    with urllib.request.urlopen(urllib.request.Request(f"https://www.wowhead.com/icon={file_id}", headers=UA),
                                timeout=15) as r:
        m = re.search(r"/icon=\d+/([a-z0-9-]+)", r.geturl())
    if not m:
        raise ValueError(f"icon {file_id} not found on Wowhead")
    return m.group(1).replace("-", "_")


def icon_image(slot):
    kind, sid = slot.get("kind"), slot.get("id")
    if kind not in ("spell", "item"):
        return None
    CACHE.mkdir(exist_ok=True)
    path = CACHE / f"{kind}-{sid}.jpg"
    if not path.exists():
        try:
            name = icon_name(kind, sid, slot.get("icon"))
            img = f"https://wow.zamimg.com/images/wow/icons/large/{name}.jpg"
            path.write_bytes(urllib.request.urlopen(urllib.request.Request(img, headers=UA), timeout=15).read())
        except Exception as e:
            print(f"  ! no icon for {slot.get('name')} ({kind} {sid}): {e}")
            return None
    return Image.open(path).convert("RGB")


def font(px):
    for f in ("/usr/share/fonts/google-noto/NotoSans-Bold.ttf", "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf",
              "/usr/share/fonts/liberation-sans/LiberationSans-Bold.ttf"):
        if Path(f).exists():
            return ImageFont.truetype(f, px)
    return ImageFont.load_default()


def text_tile(text, size):
    """Fallback tile for macros / missing icons: name on dark background."""
    tile = Image.new("RGB", (size, size), (25, 25, 30))
    d = ImageDraw.Draw(tile)
    f = font(max(10, size // 6))
    words, lines, cur = (text or "?").split(), [], ""
    for w in words:
        if d.textlength((cur + " " + w).strip(), font=f) <= size * 0.9: cur = (cur + " " + w).strip()
        else: lines.append(cur); cur = w
    lines.append(cur)
    lh = f.size * 1.15; y = (size - lh * len(lines)) / 2
    for ln in lines:
        d.text(((size - d.textlength(ln, font=f)) / 2, y), ln, font=f, fill=(230, 230, 230)); y += lh
    return tile


# ------------------------------------------------------------ sheet
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--char"); ap.add_argument("--size", type=float, default=14)
    ap.add_argument("--gap", type=float, default=4); ap.add_argument("--out")
    a = ap.parse_args()

    if not WOW:
        sys.exit("Can't find World of Warcraft with the LocalDeck addon. Set [wow] folder in " + str(CONFIG))
    files = sorted(WOW.glob("WTF/Account/*/*/*/SavedVariables/LocalDeck.lua"), key=lambda p: p.stat().st_mtime, reverse=True)
    if a.char:
        files = [f for f in files if f.parent.parent.name.lower() == a.char.lower()]
    if not files:
        sys.exit("No saved LocalDeck layout found. In WoW, set up the bar and type /reload.")
    src = files[0]
    db = lua_tables(src.read_text(encoding="utf-8")).get("LocalDeckCharDB", {})
    slots = db.get("slots", {})
    char = src.parent.parent.name
    print(f"Layout for {char}: {len(slots)} slot(s)  ({src})")

    page = Image.new("RGB", (mm(A4_MM[0]), mm(A4_MM[1])), "white")
    d = ImageDraw.Draw(page)
    size, gap = mm(a.size), mm(a.gap)
    grid_w = COLS * size + (COLS - 1) * gap
    x0, y0 = (page.width - grid_w) // 2, mm(30)

    d.text((mm(15), mm(12)), f"LocalDeck keycaps - {char}", font=font(mm(5)), fill="black")
    d.text((mm(15), mm(19)), f"icons {a.size:g} mm, print at 100% / actual size (no 'fit to page')",
           font=font(mm(3)), fill=(90, 90, 90))

    for idx in range(1, ROWS * COLS + 1):
        r, c = divmod(idx - 1, COLS)
        x, y = x0 + c * (size + gap), y0 + r * (size + gap)
        slot = slots.get(idx)
        if slot:
            tile = icon_image(slot) or text_tile(slot.get("name"), size)
            page.paste(tile.resize((size, size), Image.LANCZOS), (x, y))
            print(f"  row {r+1} key {c+1}: {slot.get('name')}")
        else:
            d.rectangle([x, y, x + size - 1, y + size - 1], outline=(200, 200, 200), width=2)
        # cut marks at the corners
        L = mm(1.5)
        for cx, cy, sx, sy in ((x, y, -1, -1), (x + size, y, 1, -1), (x, y + size, -1, 1), (x + size, y + size, 1, 1)):
            d.line([cx + sx * mm(0.5), cy, cx + sx * (mm(0.5) + L), cy], fill="black", width=2)
            d.line([cx, cy + sy * mm(0.5), cx, cy + sy * (mm(0.5) + L)], fill="black", width=2)

    # calibration ruler: should measure exactly 50 mm on paper
    ry = y0 + ROWS * (size + gap) + mm(12)
    d.line([mm(15), ry, mm(65), ry], fill="black", width=3)
    for t in range(0, 51, 10):
        d.line([mm(15 + t), ry - mm(2), mm(15 + t), ry], fill="black", width=3)
    d.text((mm(68), ry - mm(3)), "this line should measure exactly 50 mm", font=font(mm(3)), fill="black")

    outdir = Path.home() / "Documents" / "LocalDeck"
    outdir.mkdir(parents=True, exist_ok=True)
    out = Path(a.out) if a.out else outdir / f"keycaps-{char}.pdf"
    page.save(out, resolution=DPI)
    print(f"\nSaved {out}")


if __name__ == "__main__":
    main()
