import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/core/send_queue.dart';

void main() {
  Outgoing msg(String t, [int created = 0]) => Outgoing(Mesh.meshcore, 0, t, created);

  test('paces sends by the gap', () {
    fakeAsync((fa) {
      final sentAt = <String, int>{};
      int t() => fa.elapsed.inMilliseconds;
      final q = SendQueue(
        send: (m) async {
          sentAt[m.text] = t();
          return true;
        },
        isReady: () => true,
        gap: const Duration(seconds: 3),
        clock: t,
      );
      q.add(msg('a'));
      q.add(msg('b'));
      q.add(msg('c'));
      fa.elapse(const Duration(seconds: 10));
      expect(sentAt.keys, ['a', 'b', 'c']);
      expect(sentAt['b']! - sentAt['a']!, greaterThanOrEqualTo(3000));
      q.dispose();
      expect(fa.pendingTimers, isEmpty);
    });
  });

  test('waits for the radio, then sends', () {
    fakeAsync((fa) {
      var ready = false;
      final sent = <String>[];
      final q = SendQueue(
        send: (m) async {
          sent.add(m.text);
          return true;
        },
        isReady: () => ready,
        gap: const Duration(seconds: 1),
      );
      q.add(msg('a'));
      fa.flushMicrotasks();
      expect(sent, isEmpty);
      ready = true;
      q.kick();
      fa.flushMicrotasks();
      expect(sent, ['a']);
      q.dispose();
    });
  });

  test('bounded: overflow drops instead of growing', () {
    final q = SendQueue(send: (_) async => true, isReady: () => false, gap: Duration.zero, maxItems: 50);
    for (var i = 0; i < 80; i++) {
      q.add(msg('$i'));
    }
    expect(q.length, 50);
    expect(q.dropped, 30);
    q.dispose();
  });

  test('drops stale messages and gives up after repeated failures', () {
    fakeAsync((fa) {
      var t = 0;
      var attempts = 0;
      final q = SendQueue(
        send: (m) async {
          attempts++;
          return false;
        },
        isReady: () => true,
        gap: const Duration(seconds: 1),
        maxAttempts: 3,
        maxAgeMs: 10000,
        clock: () => t,
      );
      q.add(msg('fails'));
      fa.elapse(const Duration(seconds: 5));
      expect(attempts, 3);
      expect(q.length, 0);
      t = 20000;
      q.add(msg('old', 0));
      fa.elapse(const Duration(seconds: 2));
      expect(attempts, 3); // never attempted
      expect(q.dropped, 2);
      q.dispose();
    });
  });
}
