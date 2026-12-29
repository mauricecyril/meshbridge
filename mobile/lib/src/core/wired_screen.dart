// A screen that somebody wired to a bridge board (ESP32): which display chip,
// which pins, what size. The bridge's side of this, with the same names, is
// esp32/meshbridge_ble/screen_config.h; it checks everything again, pins
// included, so this file only catches what a form can catch.

/// A display chip the bridge firmware can drive.
class ScreenModel {
  /// The bridge's word for it.
  final String name;

  /// What sellers call it.
  final String label;

  /// Black and white, usually on two I2C wires. The others are color, on SPI.
  final bool oled;

  /// Panel sizes sold with this chip (upright), the usual one first.
  final List<(int, int)> sizes;

  /// Usual quarter turns and color inversion.
  final int rotation;
  final bool inverted;

  const ScreenModel(this.name, this.label, this.sizes, {this.oled = false, this.rotation = 0, this.inverted = false});

  static const all = [
    ScreenModel('ssd1306', 'SSD1306 (0.96" OLED)', [(128, 64)], oled: true),
    ScreenModel('sh1106', 'SH1106 (1.3" OLED)', [(128, 64)], oled: true),
    ScreenModel('sh1107', 'SH1107 (OLED)', [(128, 128), (64, 128)], oled: true),
    ScreenModel('st7735', 'ST7735 (small color)', [(128, 160), (80, 160), (128, 128)], rotation: 1),
    ScreenModel(
      'st7789',
      'ST7789 (color)',
      [(240, 320), (135, 240), (240, 240), (170, 320)],
      rotation: 1,
      inverted: true,
    ),
    ScreenModel('ili9341', 'ILI9341 (color)', [(240, 320)], rotation: 1),
    ScreenModel('st7796', 'ST7796 (large color)', [(320, 480)], rotation: 1),
  ];

  static ScreenModel? byName(String name) {
    for (final m in all) {
      if (m.name == name) return m;
    }
    return null;
  }
}

/// One wire between the screen and the board.
class ScreenPin {
  /// The bridge's word for it.
  final String key;
  final String label;
  final bool required;
  const ScreenPin(this.key, this.label, {this.required = false});

  static const i2c = [ScreenPin('sda', 'SDA', required: true), ScreenPin('scl', 'SCL (SCK)', required: true)];
  static const spi = [
    ScreenPin('mosi', 'MOSI (SDA, DIN)', required: true),
    ScreenPin('clk', 'Clock (SCK, SCL)', required: true),
    ScreenPin('dc', 'DC (RS, A0)', required: true),
    ScreenPin('cs', 'CS'),
  ];
  static const both = [
    ScreenPin('rst', 'Reset (RST, RES)'),
    ScreenPin('bl', 'Backlight (BL, LED)'),
    ScreenPin('pwr', 'Power switch'),
    ScreenPin('btn', 'Extra button (to GND)'),
  ];
}

/// The screen and its wiring. [values] holds the bridge's words and numbers,
/// e.g. {'sda': 21, 'scl': 22}; what is missing gets the bridge's default.
class WiredScreen {
  final ScreenModel model;
  final Map<String, int> values;
  const WiredScreen(this.model, this.values);

  static const keys = {
    'sda', 'scl', 'addr', 'mosi', 'clk', 'cs', 'dc', 'mhz', 'rst', 'bl', 'bllow', //
    'pwr', 'pwrhigh', 'btn', 'w', 'h', 'ox', 'oy', 'rot', 'inv',
  };

  /// The GPIO of [key], or null if that wire is not connected.
  int? pin(String key) {
    final v = values[key];
    return v == null || v < 0 ? null : v;
  }

  bool get isI2c => pin('sda') != null || (model.oled && pin('mosi') == null);

  /// What is wrong with the wiring, or null. Pins the chip can't use are
  /// found by the bridge.
  String? get problem {
    for (final p in isI2c ? ScreenPin.i2c : ScreenPin.spi) {
      if (p.required && pin(p.key) == null) return '${p.label} needs a pin';
    }
    final used = <int>{};
    for (final p in [...ScreenPin.i2c, ...ScreenPin.spi, ...ScreenPin.both]) {
      final n = pin(p.key);
      if (n != null && !used.add(n)) return 'GPIO $n is used twice';
    }
    return null;
  }

  /// "ssd1306 sda=21 scl=22", as the bridge's "screen set" command takes it.
  String get command => [
    model.name,
    for (final e in values.entries)
      if (keys.contains(e.key)) '${e.key}=${e.value}',
  ].join(' ');

  /// Reads the words of the bridge's "screen" line. Null if this app does not
  /// know the display.
  static WiredScreen? parse(String name, Map<String, String> words) {
    final model = ScreenModel.byName(name);
    if (model == null) return null;
    return WiredScreen(model, {
      for (final k in keys)
        if (int.tryParse(words[k] ?? '') case final v? when v >= -1 && v <= 999) k: v,
    });
  }
}

/// Wiring people are likely to have, to start from.
class ScreenPreset {
  final String label;

  /// Chips it fits, as in the bridge's "hello" line.
  final Set<String> chips;
  final String model;
  final Map<String, int> values;
  const ScreenPreset(this.label, this.chips, this.model, this.values);

  WiredScreen get screen => WiredScreen(ScreenModel.byName(model)!, values);

  static List<ScreenPreset> forChip(String? chip) => [
    for (final p in all)
      if (p.chips.contains(chip)) p,
  ];

  // Pins of the boards from their makers' or Arduino's pin files. The plain
  // modules use the I2C pins most guides for that chip show.
  static const all = [
    ScreenPreset('0.96" OLED on GPIO 21 and 22', {'esp32'}, 'ssd1306', {'sda': 21, 'scl': 22}),
    ScreenPreset('1.3" OLED on GPIO 21 and 22', {'esp32'}, 'sh1106', {'sda': 21, 'scl': 22}),
    ScreenPreset(
      'LilyGO T-Display',
      {'esp32'},
      'st7789',
      {
        'mosi': 19, 'clk': 18, 'cs': 5, 'dc': 16, 'rst': 23, 'bl': 4, 'btn': 35, 'w': 135, 'h': 240, //
      },
    ),
    ScreenPreset('LilyGO / TTGO LoRa32 V1', {'esp32'}, 'ssd1306', {'sda': 4, 'scl': 15, 'rst': 16}),
    ScreenPreset('LilyGO / TTGO LoRa32 V2, T-Beam with OLED', {'esp32'}, 'ssd1306', {'sda': 21, 'scl': 22}),
    ScreenPreset('Heltec WiFi LoRa 32 V2', {'esp32'}, 'ssd1306', {'sda': 4, 'scl': 15, 'rst': 16, 'pwr': 21}),
    ScreenPreset(
      'ESP32-2432S028 ("Cheap Yellow Display")',
      {'esp32'},
      'ili9341',
      {
        'mosi': 13, 'clk': 14, 'cs': 15, 'dc': 2, 'bl': 21, //
      },
    ),
    ScreenPreset('0.96" OLED on GPIO 8 and 9', {'esp32s3'}, 'ssd1306', {'sda': 8, 'scl': 9}),
    ScreenPreset('0.96" OLED on a XIAO ESP32S3 (D4, D5)', {'esp32s3'}, 'ssd1306', {'sda': 5, 'scl': 6}),
    ScreenPreset('LilyGO T3-S3', {'esp32s3'}, 'ssd1306', {'sda': 18, 'scl': 17}),
    ScreenPreset('Heltec WiFi LoRa 32 V3', {'esp32s3'}, 'ssd1306', {'sda': 17, 'scl': 18, 'rst': 21, 'pwr': 36}),
    ScreenPreset('0.96" OLED on GPIO 6 and 7', {'esp32c3', 'esp32c6'}, 'ssd1306', {'sda': 6, 'scl': 7}),
  ];
}
