import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/filters.dart';
import 'package:meshbridge_mobile/src/core/text.dart';

void main() {
  group('splitUtf8 (mirrors the Linux bridge)', () {
    test('short text untouched', () => expect(splitUtf8('hello', 50), ['hello']));

    test('respects byte limit and numbers parts', () {
      final text = List.filled(40, 'word').join(' ');
      final parts = splitUtf8(text, 60);
      expect(parts.length, greaterThan(1));
      expect(parts.every((p) => utf8Length(p) <= 60), isTrue);
      expect(parts.first, endsWith('(1/${parts.length})'));
    });

    test('multibyte and very long words are cut on character boundaries', () {
      final text = '${'ü' * 80} ${'✓' * 30}';
      final parts = splitUtf8(text, 50);
      expect(parts.every((p) => utf8Length(p) <= 50), isTrue);
      final rejoined = parts.map((p) => p.substring(0, p.lastIndexOf(' ('))).join();
      expect(rejoined.replaceAll(' ', ''), text.replaceAll(' ', ''));
    });

    test('caps the number of parts at 9 with an ellipsis', () {
      final parts = splitUtf8(List.filled(400, 'word').join(' '), 60);
      expect(parts.length, 9);
      expect(parts.every((p) => utf8Length(p) <= 60), isTrue);
      expect(parts.last, contains('…'));
    });

    test('emoji (surrogate pairs) are never split', () {
      final parts = splitUtf8('😀' * 100, 40);
      for (final p in parts) {
        expect(p.contains('�'), isFalse);
        expect(utf8Length(p), lessThanOrEqualTo(40));
      }
    });
  });

  group('cleanText', () {
    test('strips control and bidi characters, collapses whitespace', () {
      final out = cleanText('hi\x1b[31mevil\u202e\x00  \n there');
      expect(out, 'hi[31mevil there');
    });
    test('truncates names by code points', () {
      expect(cleanText('x' * 50, 20), 'x' * 20);
      expect(cleanText('😀' * 30, 5), '😀' * 5);
    });
  });

  group('Deduper', () {
    test('normalises whitespace and case, expires, stays bounded', () {
      var now = 0;
      final d = Deduper(ttlMs: 1000, maxEntries: 500, clock: () => now);
      d.add('Hello   World');
      expect(d.contains('hello world'), isTrue);
      expect(d.contains('other'), isFalse);
      now = 1001;
      expect(d.contains('hello world'), isFalse);
      for (var i = 0; i < 5000; i++) {
        d.add('msg $i');
      }
      expect(d.length, lessThanOrEqualTo(500));
    });
  });

  group('RateLimiter', () {
    test('sliding window per key', () {
      var now = 0;
      final r = RateLimiter(perMinute: 3, clock: () => now);
      expect([for (var i = 0; i < 4; i++) r.allow('a')], [true, true, true, false]);
      expect(r.allow('b'), isTrue);
      now = 60000;
      expect(r.allow('a'), isTrue);
    });
    test('zero disables', () {
      final r = RateLimiter(perMinute: 0);
      expect(List.generate(100, (_) => r.allow('a')).every((x) => x), isTrue);
    });
    test('bounded under a flood of senders', () {
      final r = RateLimiter(perMinute: 5, maxKeys: 1000, clock: () => 0);
      for (var i = 0; i < 20000; i++) {
        r.allow('s$i');
      }
      expect(r.trackedKeys, lessThanOrEqualTo(1001));
    });
  });
}
