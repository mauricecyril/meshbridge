// Draws the bridge's screens on a computer, with the firmware's own page and
// drawing code, to check layouts and make the pictures in docs/img.
//
//   git clone --depth 1 --branch 1.3.2 https://github.com/lovyan03/LovyanGFX /tmp/LovyanGFX
//   tools/screen-preview/build.sh /tmp/LovyanGFX out/      # needs libsdl2-dev, python3 + pillow
//
// Writes one .pbm-style text dump per page to stdout; build.sh turns them
// into one PNG per screen size.
#include "screen_draw.h"

static void dump(const char *name, int w, int h, const ScreenPage &p) {
  LGFX_Sprite c;
  c.setColorDepth(1);
  c.createSprite(w, h);
  drawScreenPage(c, p);
  printf("page %s %d %d\n", name, w, h);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) putchar(c.readPixel(x, y) ? '1' : '0');
    putchar('\n');
  }
}

int main(int argc, char **argv) {
  const int w = argc > 1 ? atoi(argv[1]) : 128, h = argc > 2 ? atoi(argv[2]) : 64;
  Settings s;
  const ChannelPair pairs[] = {{0, 0, DIR_BOTH}, {2, 1, DIR_MC_TO_MT}};
  const char *why;
  settingsFromDefaults(s, "", -1, "", -1, pairs, 2, -1, &why);
  BridgeView v = {};
  v.radio[RADIO_MT] = {true, true, false, "ready", ""};
  v.radio[RADIO_MC] = {true, false, false, "waiting", "not_found"};
  v.sent[0] = 12; v.sent[1] = 8; v.dropped = 2;
  v.otaPercent = -1;
  v.deviceName = "MeshBridge-A1B2"; v.version = "0.2.0"; v.board = "M5STICK"; v.bootReason = "power_on";
  v.freeHeap = 123456; v.uptime = 11100;
  v.phone.passkey = NO_PIN;
  uint32_t now = 11100000;
  v.lastSent[0] = now - 200000; v.lastSent[1] = now - 5000;
  ScreenUi ui;
  ui.begin(now);
  ScreenPage p;
  auto show = [&](const char *name) { ui.update(BUTTON_NONE, v, s, now); ui.page(p, v, s, now); dump(name, w, h, p); };
  auto press = [&](int n) { while (n--) ui.update(BUTTON_PRESS, v, s, now); };
  auto hold = [&] { ui.update(BUTTON_HOLD, v, s, now); };
  show("status");
  press(1); show("messages");
  press(1); show("channels");
  press(1); hold(); v.phone.pairingLeft = 107; v.phone.passkey = 482913; show("phone");
  v.phone.pairingLeft = 0;
  press(1); show("about");
  press(1); show("settings");
  hold(); press(1); show("menu");
  hold(); show("relay");
  hold(); press(1); show("edit");
  v.radio[RADIO_MT].ready = false; v.radio[RADIO_MT].pinWaiting = true; show("pin");
}
