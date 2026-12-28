// screen_draw.h: draws a ScreenPage with LovyanGFX, on any screen size.
// Shared by the firmware (screen.cpp) and tools/screen-preview, which makes
// the pictures in the docs.
#pragma once
#include <LovyanGFX.hpp>
#include "screen_logic.h"

// `c` is a 1-bit canvas as big as the screen: 1 = lit, 0 = dark.
static inline void drawScreenPage(LGFX_Sprite &c, const ScreenPage &p) {
  const int w = c.width(), h = c.height();
  // The largest font with room for 21 characters across.
  int charH;
  if (w >= 21 * 14) { c.setFont(&fonts::FreeMonoBold12pt7b); charH = 24; }
  else if (w >= 21 * 11) { c.setFont(&fonts::FreeMonoBold9pt7b); charH = 18; }
  else { c.setFont(&fonts::Font0); charH = 8; }  // 6x8
  const int titleH = charH + (h > 64 ? 6 : 2);
  const int pitch = (h - titleH - 2) / SCREEN_LINES;
  const int x = (w - 21 * c.textWidth("0")) / 2 + (w <= 160 ? 1 : 0);
  c.setTextDatum(textdatum_t::middle_left);
  c.fillScreen(0);
  c.fillRect(0, 0, w, titleH, 1);
  c.setTextColor(0);
  c.drawString(p.title, x, titleH / 2);
  for (int i = 0; i < SCREEN_LINES; i++) {
    const int y = titleH + 2 + i * pitch;
    if (i == p.selected) c.fillRect(0, y - 1, w, pitch, 1);
    c.setTextColor(i == p.selected ? 0 : 1);
    c.drawString(p.line[i], x, y + pitch / 2 - 1);
  }
}
