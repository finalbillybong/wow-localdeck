// LocalDeck custom firmware
// ------------------------------------------------------------------
// Keys and lights over the USB serial port; no Wi-Fi, no Bluetooth.
//
// Key numbering is PHYSICAL: 1 = top-left, 6 = top-right, 24 = bottom-right.
//
// Device -> host (one line each):
//   LD HELLO <version>        on boot and in reply to "?"
//   P <n>                     key n pressed
//   R <n>                     key n released
//
// Host -> device (one line each; n = 1..24, or * for all keys):
//   ?                         -> LD HELLO
//   L <n> off
//   L <n> solid   <rrggbb>
//   L <n> pulse   <rrggbb> <period_ms>     breathing
//   L <n> blink   <rrggbb> <period_ms>
//   L <n> rainbow <period_ms>              colour cycle on that key
//   L <n> flash   <rrggbb> <ms>            one-shot fade, then back to the previous effect
//   B <0-255>                 global brightness (default 90; capped for USB power)
//   K <0|1>                   local white blip on key press (default 1)
//
// After the boot sweep the deck stays dark until the host sends its first L command
// (the app only connects while WoW is running).

#include <Arduino.h>
#include <Adafruit_NeoPixel.h>

#define FW_VERSION "1.2"

static const uint8_t ROW_PINS[4] = {21, 20, 3, 7};      // matrix row 0 = bottom row of the deck
static const uint8_t COL_PINS[6] = {0, 1, 10, 4, 5, 6};
static const uint8_t LED_PIN = 8;
static const int NKEYS = 24;
static const uint8_t MAX_BRIGHTNESS = 160;               // ~1.5A worst case at 255 is too much for USB

Adafruit_NeoPixel strip(NKEYS, LED_PIN, NEO_GRB + NEO_KHZ800);

// Physical key (0-based, top-left = 0) <-> matrix/LED index (row 0 = bottom)
static inline int physFromMatrix(int r, int c) { return (3 - r) * 6 + c; }
static inline int ledFromPhys(int p) { return (3 - p / 6) * 6 + p % 6; }

// ---------------------------------------------------------------- effects
enum Mode : uint8_t { OFF, SOLID, PULSE, BLINK, RAINBOW };

struct Effect {
  Mode mode = OFF;
  uint32_t color = 0;
  uint32_t period = 1000;
  uint32_t start = 0;
};

struct KeyLight {
  Effect fx;
  uint32_t flashColor = 0, flashStart = 0, flashLen = 0;  // overlay
};

KeyLight lights[NKEYS];
uint8_t brightness = 90;
bool localBlip = true;
bool hostSeen = false;

static uint32_t scaleColor(uint32_t c, float f) {
  uint8_t r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF;
  return Adafruit_NeoPixel::Color(r * f, g * f, b * f);
}

static uint32_t blend(uint32_t a, uint32_t b, float t) {  // t=1 -> b
  uint8_t ar = (a >> 16) & 0xFF, ag = (a >> 8) & 0xFF, ab = a & 0xFF;
  uint8_t br = (b >> 16) & 0xFF, bg = (b >> 8) & 0xFF, bb = b & 0xFF;
  return Adafruit_NeoPixel::Color(ar + (br - ar) * t, ag + (bg - ag) * t, ab + (bb - ab) * t);
}

static uint32_t effectColor(const Effect &fx, uint32_t now, int phys) {
  uint32_t t = now - fx.start;
  switch (fx.mode) {
    case SOLID: return fx.color;
    case PULSE: {
      float ph = (float)(t % fx.period) / fx.period;           // 0..1
      float f = 0.15f + 0.85f * (0.5f - 0.5f * cosf(ph * 2 * PI));
      return scaleColor(fx.color, f);
    }
    case BLINK: return (t % fx.period) < fx.period / 2 ? fx.color : 0;
    case RAINBOW: {
      uint16_t hue = (uint32_t)((uint64_t)(t % fx.period) * 65536 / fx.period) + phys * 2731;
      return Adafruit_NeoPixel::ColorHSV(hue, 255, 255);
    }
    default: return 0;
  }
}

static void waitingAnimation(uint32_t now) {
  (void)now;
  for (int p = 0; p < NKEYS; p++) strip.setPixelColor(ledFromPhys(p), 0);   // dark: no app connected
}

static void renderLights() {
  static uint32_t last = 0;
  uint32_t now = millis();
  if (now - last < 16) return;  // ~60 fps
  last = now;
  if (!hostSeen) {
    waitingAnimation(now);
  }
  for (int p = 0; p < NKEYS; p++) {
    KeyLight &k = lights[p];
    uint32_t c = hostSeen ? effectColor(k.fx, now, p) : strip.getPixelColor(ledFromPhys(p));
    if (k.flashLen) {
      uint32_t e = now - k.flashStart;
      if (e >= k.flashLen) k.flashLen = 0;
      else c = blend(c, k.flashColor, 1.0f - (float)e / k.flashLen);
    }
    strip.setPixelColor(ledFromPhys(p), c);
  }
  strip.setBrightness(min(brightness, MAX_BRIGHTNESS));
  strip.show();
}

// ---------------------------------------------------------------- keys
static bool keyState[NKEYS];        // debounced, physical index
static uint32_t keyChanged[NKEYS];  // last raw change time
static bool keyRaw[NKEYS];
static const uint32_t DEBOUNCE_MS = 5;

static void scanKeys() {
  uint32_t now = millis();
  for (int r = 0; r < 4; r++) {
    pinMode(ROW_PINS[r], OUTPUT);
    digitalWrite(ROW_PINS[r], LOW);
    delayMicroseconds(10);
    for (int c = 0; c < 6; c++) {
      int p = physFromMatrix(r, c);
      bool down = digitalRead(COL_PINS[c]) == LOW;
      if (down != keyRaw[p]) { keyRaw[p] = down; keyChanged[p] = now; }
      if (keyRaw[p] != keyState[p] && now - keyChanged[p] >= DEBOUNCE_MS) {
        keyState[p] = keyRaw[p];
        Serial.printf("%c %d\n", keyState[p] ? 'P' : 'R', p + 1);
        if (keyState[p] && localBlip) {
          lights[p].flashColor = 0xFFFFFF; lights[p].flashStart = now; lights[p].flashLen = 150;
        }
      }
    }
    pinMode(ROW_PINS[r], INPUT);   // no diodes: release the row instead of driving it high
  }
}

// ---------------------------------------------------------------- host commands
static void setEffect(int key, const Effect &fx) {   // key -1 = all
  for (int p = 0; p < NKEYS; p++)
    if (key < 0 || key == p) lights[p].fx = fx;
}

static void handleLine(char *line) {
  char *cmd = strtok(line, " ");
  if (!cmd) return;
  if (!strcmp(cmd, "?")) { Serial.println("LD HELLO " FW_VERSION); return; }
  if (!strcmp(cmd, "B")) { char *v = strtok(nullptr, " "); if (v) brightness = constrain(atoi(v), 0, 255); return; }
  if (!strcmp(cmd, "K")) { char *v = strtok(nullptr, " "); if (v) localBlip = atoi(v) != 0; return; }
  if (strcmp(cmd, "L")) return;

  char *k = strtok(nullptr, " "), *m = strtok(nullptr, " ");
  if (!k || !m) return;
  int key = (!strcmp(k, "*")) ? -1 : atoi(k) - 1;
  if (key < -1 || key >= NKEYS) return;
  char *a = strtok(nullptr, " "), *b = strtok(nullptr, " ");
  Effect fx;
  fx.start = millis();
  hostSeen = true;
  if (!strcmp(m, "off")) fx.mode = OFF;
  else if (!strcmp(m, "solid") && a) { fx.mode = SOLID; fx.color = strtoul(a, nullptr, 16); }
  else if (!strcmp(m, "pulse") && a) { fx.mode = PULSE; fx.color = strtoul(a, nullptr, 16); fx.period = b ? max(100, atoi(b)) : 1500; }
  else if (!strcmp(m, "blink") && a) { fx.mode = BLINK; fx.color = strtoul(a, nullptr, 16); fx.period = b ? max(50, atoi(b)) : 500; }
  else if (!strcmp(m, "rainbow")) { fx.mode = RAINBOW; fx.period = a ? max(200, atoi(a)) : 2000; }
  else if (!strcmp(m, "flash") && a) {
    uint32_t col = strtoul(a, nullptr, 16), len = b ? max(20, atoi(b)) : 300;
    for (int p = 0; p < NKEYS; p++)
      if (key < 0 || key == p) { lights[p].flashColor = col; lights[p].flashStart = millis(); lights[p].flashLen = len; }
    return;
  } else return;
  setEffect(key, fx);
}

static void readSerial() {
  static char buf[96];
  static size_t len = 0;
  while (Serial.available()) {
    char ch = Serial.read();
    if (ch == '\n' || ch == '\r') {
      if (len) { buf[len] = 0; handleLine(buf); len = 0; }
    } else if (len < sizeof(buf) - 1) {
      buf[len++] = ch;
    }
  }
}

// ---------------------------------------------------------------- main
void setup() {
  Serial.setRxBufferSize(2048);   // room for a full light refresh from the host
  Serial.begin(115200);
  Serial.setTxTimeoutMs(0);   // never block when no host is listening
  for (int r = 0; r < 4; r++) pinMode(ROW_PINS[r], INPUT);
  for (int c = 0; c < 6; c++) pinMode(COL_PINS[c], INPUT_PULLUP);
  strip.begin();
  strip.setBrightness(brightness);
  strip.clear(); strip.show();
  // boot sweep so you can see the firmware started
  for (int p = 0; p < NKEYS; p++) {
    strip.setPixelColor(ledFromPhys(p), Adafruit_NeoPixel::ColorHSV(p * 2731, 255, 120));
    strip.show(); delay(15);
  }
  delay(200);
  Serial.println("LD HELLO " FW_VERSION);
}

void loop() {
  scanKeys();
  readSerial();
  renderLights();
  delay(1);
}
