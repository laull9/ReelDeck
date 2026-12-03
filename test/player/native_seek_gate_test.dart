import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reel_deck/player/playback_ready.dart';

void main() {
  test('原生跳转未返回时，超时和连点不继续堆积命令', () async {
    final gate = NativeSeekGate();
    final nativeReply = Completer<void>();
    var tail = Future<void>.value();
    var submissions = 0;
    var paused = false;

    // 模拟 media_kit 共用的命令锁，而非只阻塞画面确认。
    Future<void> enqueue(Future<void> Function() command) {
      return tail = tail.then((_) => command());
    }

    Future<void> seek() {
      submissions++;
      return enqueue(() => nativeReply.future);
    }

    await expectLater(
      gate.run(seek, deadline: PlaybackDeadline(timeout: Duration.zero)),
      throwsA(isA<TimeoutException>()),
    );
    final pause = enqueue(() async => paused = true);
    for (var i = 0; i < 5; i++) {
      await expectLater(
        gate.run(seek, deadline: PlaybackDeadline(timeout: Duration.zero)),
        throwsA(isA<StateError>()),
      );
    }
    expect(submissions, 1);
    expect(paused, false);
    var drained = false;
    final drain = gate.drain().then((_) => drained = true);
    await Future<void>.delayed(Duration.zero);
    expect(drained, false);

    nativeReply.complete();
    await pause;
    await drain;
    expect(paused, true);
    await gate.run(seek, deadline: PlaybackDeadline());
    expect(submissions, 2);
  });

  test('超时后的原生命令报错不会泄漏，退出后可再次定位', () async {
    final gate = NativeSeekGate();
    final nativeReply = Completer<void>();
    await expectLater(
      gate.run(
        () => nativeReply.future,
        deadline: PlaybackDeadline(timeout: Duration.zero),
      ),
      throwsA(isA<TimeoutException>()),
    );
    final drain = gate.drain();
    nativeReply.completeError(StateError('模拟原生命令失败'));
    await drain;
    await gate.run(() async {}, deadline: PlaybackDeadline());
  });
}
