// Simple drawings of the board types, so people can find theirs by shape
// (the same drawings as the web flasher's, flasher/img). No photos: they
// are only meant to tell "a small cube" from "a long dev board".

import 'package:material_ui/material_ui.dart';

class BoardPicture extends StatelessWidget {
  /// cube, devkit, xiao, heltec, core or nrf (from firmware.json).
  final String kind;
  final double size;
  const BoardPicture(this.kind, {super.key, this.size = 56});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: 'Drawing of a $kind board',
      child: CustomPaint(
        size: Size.square(size),
        painter: _BoardPainter(kind, scheme.primary, scheme.onSurfaceVariant, scheme.surfaceContainerHighest),
      ),
    );
  }
}

class _BoardPainter extends CustomPainter {
  final String kind;
  final Color accent, line, fill;
  _BoardPainter(this.kind, this.accent, this.line, this.fill);

  @override
  void paint(Canvas canvas, Size s) {
    final w = s.width, h = s.height;
    final stroke = Paint()
      ..color = line
      ..style = PaintingStyle.stroke
      ..strokeWidth = w / 28;
    final body = Paint()..color = fill;
    final hot = Paint()..color = accent;
    RRect r(double x, double y, double bw, double bh, [double rad = 0.06]) =>
        RRect.fromRectAndRadius(Rect.fromLTWH(x * w, y * h, bw * w, bh * h), Radius.circular(rad * w));
    void box(RRect rr) {
      canvas.drawRRect(rr, body);
      canvas.drawRRect(rr, stroke);
    }

    void usb(double x, double y) => canvas.drawRRect(r(x, y, 0.22, 0.09, 0.03), hot);
    void button(double x, double y, [double d = 0.1]) => canvas.drawCircle(Offset(x * w, y * h), d * w / 2, hot);

    switch (kind) {
      case 'cube': // M5Stack Atom / AtomS3: a small square block, USB-C at the bottom
        box(r(0.18, 0.14, 0.64, 0.64, 0.12));
        canvas.drawRRect(r(0.3, 0.26, 0.4, 0.4, 0.06), stroke); // button / screen on top
        usb(0.39, 0.8);
      case 'xiao': // Seeed XIAO: a tiny board, USB-C at one end
        box(r(0.3, 0.2, 0.4, 0.58, 0.05));
        usb(0.39, 0.12);
        button(0.4, 0.68, 0.07);
        button(0.6, 0.68, 0.07);
      case 'heltec': // Heltec LoRa 32: dev board with a screen and an antenna
        box(r(0.08, 0.22, 0.84, 0.5));
        canvas.drawRect(Rect.fromLTWH(0.28 * w, 0.32 * h, 0.4 * w, 0.24 * h), stroke);
        usb(0.0, 0.42);
        button(0.82, 0.32);
        button(0.82, 0.6);
      case 'core': // M5Stack Core: a square box with a screen and three buttons
        box(r(0.12, 0.12, 0.76, 0.76, 0.1));
        canvas.drawRect(Rect.fromLTWH(0.24 * w, 0.22 * h, 0.52 * w, 0.38 * h), stroke);
        for (final x in [0.3, 0.5, 0.7]) {
          button(x, 0.74, 0.09);
        }
      case 'stick': // M5Stick: a narrow upright stick with a screen and one button
        box(r(0.3, 0.08, 0.4, 0.84, 0.06));
        canvas.drawRect(Rect.fromLTWH(0.375 * w, 0.17 * h, 0.25 * w, 0.47 * h), stroke);
        button(0.5, 0.78);
      case 'nrf': // nRF52840 node: a rounded case
        box(r(0.16, 0.18, 0.68, 0.64, 0.2));
        usb(0.39, 0.84);
        button(0.5, 0.5, 0.14);
      default: // devkit: a long board, USB at one end, two buttons
        box(r(0.08, 0.3, 0.84, 0.4));
        usb(0.0, 0.45);
        button(0.24, 0.38);
        button(0.24, 0.62);
        canvas.drawRect(Rect.fromLTWH(0.48 * w, 0.4 * h, 0.3 * w, 0.2 * h), stroke); // the chip's metal can
    }
  }

  @override
  bool shouldRepaint(_BoardPainter old) =>
      old.kind != kind || old.accent != accent || old.line != line || old.fill != fill;
}
