import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reel_deck/database/database.dart';
import 'package:reel_deck/database/library_store.dart';
import 'package:reel_deck/feed/feed_controller.dart';
import 'package:reel_deck/feed/feed_gestures.dart';
import 'package:reel_deck/feed/widgets/progress_bar.dart';
import 'package:reel_deck/player/player_pool.dart';
import 'package:reel_deck/sources/source.dart';
import 'package:reel_deck/sources/source_manager.dart';

import '../support/fake_player.dart';

void main() {
  const surface = ValueKey('surface');
  for (final scenario in [
    '动画切换',
    '无动画切换',
    '动画结束时不可切换',
    '队列边界',
    '短滑回弹',
    '只有点按',
  ]) {
    testWidgets('点进度条后$scenario', (tester) async {
      late AppDatabase db;
      late SourceManager sources;
      late FeedController feed;
      late Directory directory;
      await tester.runAsync(() async {
        directory = await Directory.systemTemp.createTemp('seek-during-switch');
        for (final name in ['a.mp4', 'b.mp4']) {
          await File('${directory.path}/$name').writeAsString('video fixture');
        }
        db = AppDatabase.forTesting(NativeDatabase.memory());
        final store = LibraryStore(db);
        sources = _FixtureSources(store: store, folder: directory.path);
        final source = Source(
          id: 1,
          name: 'fixture',
          locator: directory.path,
          lastKnownPath: directory.path,
          platform: 'test',
        );
        await store.saveSource(source);
        sources.addSource(source);
        await sources.scanSource(source);
        feed = FeedController(
          sourceManager: sources,
          store: store,
          pool: PlayerPool(playerFactory: _CountingPlayer.new),
        );
        feed.settings.update(preloadNext: false);
        await feed.initialize();
        await feed.settled;
      });
      final old = feed.player! as _CountingPlayer;
      final original = feed.displayedMediaId;
      final target = feed.queue.nextId!;
      final animations = scenario != '无动画切换';
      final committed =
          scenario == '动画切换' || scenario == '无动画切换' || scenario == '动画结束时不可切换';
      final shouldSwitch = scenario == '动画切换' || scenario == '无动画切换';
      var allowed = scenario != '队列边界';
      var starts = 0;
      var switches = 0;
      void noop() {}

      Future<void> mount() => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: feed,
              builder: (context, _) => FeedGestureHandler(
                animations: animations,
                displayedMediaId: feed.displayedMediaId,
                canGoNext: allowed && feed.canGoNext,
                onSwitchStart: () {
                  starts++;
                  return feed.holdSeekForSwitch();
                },
                onNext: () {
                  switches++;
                  return feed.next();
                },
                onPrevious: feed.previous,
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
                  position: feed.position,
                  duration: feed.duration,
                  onSeek: feed.seekFromProgressBar,
                ),
                child: const ColoredBox(key: surface, color: Colors.black),
              ),
            ),
          ),
        ),
      );

      try {
        await mount();
        await tester.tap(find.byType(FeedProgressBar));
        if (scenario == '短滑回弹') {
          await tester.timedDrag(
            find.byKey(surface),
            const Offset(0, -30),
            const Duration(milliseconds: 100),
          );
        } else if (scenario != '只有点按') {
          await tester.drag(find.byKey(surface), const Offset(0, -200));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 130));
        expect(starts, committed ? 1 : 0);
        if (committed) expect(old.seeks, isEmpty);
        if (committed && animations) expect(switches, 0);
        if (scenario == '动画结束时不可切换') {
          allowed = false;
          await mount();
        }
        await tester.pumpAndSettle();
        expect(switches, shouldSwitch ? 1 : 0);
        expect(feed.displayedMediaId, shouldSwitch ? target : original);
        expect(
          old.seeks,
          shouldSwitch ? isEmpty : [const Duration(seconds: 30)],
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(() async {
          await feed.close();
          feed.settings.dispose();
          sources.dispose();
          await db.close();
          await directory.delete(recursive: true);
        });
      }
    });
  }
}

class _CountingPlayer extends FakePlayerService {
  final seeks = <Duration>[];

  @override
  Future<void> seekTo(Duration position) {
    seeks.add(position);
    return super.seekTo(position);
  }
}

class _FixtureSources extends SourceManager {
  _FixtureSources({required super.store, required this.folder});

  final String folder;

  @override
  Future<String?> resolveMediaPath(Media media) async =>
      '$folder/${media.relativePath}';
}
