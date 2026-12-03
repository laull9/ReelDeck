import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reel_deck/feed/feed_gestures.dart';
import 'package:reel_deck/feed/widgets/progress_bar.dart';

void main() {
  for (final scenario in [
    '动画切换',
    '无动画切换',
    '动画结束时不可切换',
    '队列边界',
    '短滑回弹',
    '只有点按',
  ]) {
    testWidgets('点进度条后$scenario', (tester) async {
      final seeks = <Duration>[];
      Duration? pending;
      var held = false;
      var starts = 0;
      var switches = 0;
      var taps = 0;
      var timerElapsed = false;
      final animations = scenario != '无动画切换';
      final shouldSwitch = scenario == '动画切换' || !animations;
      final revalidation = scenario == '动画结束时不可切换';
      final committed = shouldSwitch || revalidation;
      var allowed = scenario != '队列边界';
      void noop() {}
      void sendIfReady() {
        if (held || !timerElapsed || pending == null) return;
        seeks.add(pending!);
        pending = null;
      }

      Future<void> mount() => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FeedGestureHandler(
              animations: animations,
              doubleTapFavorite: false,
              canGoNext: allowed,
              onSwitchStart: () {
                starts++;
                held = true;
                return () {
                  held = false;
                  sendIfReady();
                };
              },
              onNext: () {
                switches++;
                pending = null;
              },
              onPrevious: noop,
              onTogglePlayPause: noop,
              onToggleFavorite: noop,
              onSeekForward: noop,
              onSeekBackward: noop,
              onSeekForwardLarge: noop,
              onSeekBackwardLarge: noop,
              onHideVideo: noop,
              onHideFolder: noop,
              onReshuffle: noop,
              onToggleInfo: noop,
              bottomOverlay: FeedProgressBar(
                position: Duration.zero,
                duration: const Duration(seconds: 60),
                onSeek: (target) {
                  taps++;
                  pending = target;
                  Timer(const Duration(milliseconds: 120), () {
                    timerElapsed = true;
                    sendIfReady();
                  });
                },
              ),
              child: const ColoredBox(
                key: ValueKey('video-surface'),
                color: Colors.black,
              ),
            ),
          ),
        ),
      );

      await mount();
      await tester.tap(find.byType(FeedProgressBar));
      expect(taps, 1);
      if (scenario == '动画切换') {
        final swipe = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('video-surface'))),
        );
        await swipe.moveBy(const Offset(0, -35));
        await tester.pump(const Duration(milliseconds: 10));
        await swipe.moveBy(const Offset(0, -170));
        await swipe.up();
      } else if (scenario != '只有点按') {
        // 驱动实际垂直手势的更新和结束回调，固定距离和速度。
        final drag = tester.widget<GestureDetector>(
          find.byWidgetPredicate(
            (w) => w is GestureDetector && w.onVerticalDragEnd != null,
          ),
        );
        final delta = scenario == '短滑回弹' ? -25.0 : -140.0;
        drag.onVerticalDragUpdate!(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: Offset(0, delta),
            primaryDelta: delta,
          ),
        );
        final speed = scenario == '短滑回弹' ? 0.0 : -600.0;
        drag.onVerticalDragEnd!(
          DragEndDetails(
            velocity: Velocity(pixelsPerSecond: Offset(0, speed)),
            primaryVelocity: speed,
          ),
        );
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 130));
      expect(starts, committed ? 1 : 0);
      expect(timerElapsed, true);
      if (committed) expect(seeks, isEmpty);
      if (committed && animations) expect(switches, 0);
      if (revalidation) {
        allowed = false;
        await mount();
      }
      await tester.pumpAndSettle();
      expect(held, false);
      expect(switches, shouldSwitch ? 1 : 0);
      expect(seeks, shouldSwitch ? isEmpty : [const Duration(seconds: 30)]);
    });
  }
}
