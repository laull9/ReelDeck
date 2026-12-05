import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reel_deck/database/database.dart';
import 'package:reel_deck/database/library_store.dart';
import 'package:reel_deck/database/state_dao.dart';
import 'package:reel_deck/feed/feed_controller.dart';
import 'package:reel_deck/player/player_pool.dart';
import 'package:reel_deck/player/player_service.dart';
import 'package:reel_deck/sources/source.dart';
import 'package:reel_deck/sources/source_manager.dart';

import '../support/fake_player.dart';

void main() {
  late Directory folder;
  late DelayedDatabase db;
  late FailingResolver sources;
  late FeedController feed;
  Future<void>? checkedClose;

  setUp(() async {
    checkedClose = null;
    folder = await Directory.systemTemp.createTemp('reeldeck-handoff');
    for (final name in ['a', 'b', 'c']) {
      await File('${folder.path}/$name.mp4').writeAsString('fixture');
    }
    db = DelayedDatabase();
    final store = LibraryStore(db);
    sources = FailingResolver(store: store);
    final source = Source(
      id: 1,
      name: '测试',
      locator: folder.path,
      lastKnownPath: folder.path,
      platform: 'test',
    );
    await store.saveSource(source);
    sources.addSource(source);
    await sources.scanSource(source);
    feed = FeedController(
      sourceManager: sources,
      store: store,
      pool: PlayerPool(playerFactory: HeldFrameSeekPlayer.new),
    );
    await feed.initialize();
    await feed.settled;
  });

  tearDown(() async {
    if (!db.delayed.release.isCompleted) db.delayed.release.complete();
    await (checkedClose ?? feed.close());
    sources.dispose();
    feed.settings.dispose();
    await db.close();
    await folder.delete(recursive: true);
  });

  test('新画面已经播放时，慢速写盘不能冻结进度和播放状态', () async {
    db.delayed.delay = true;
    final opening = feed.next();
    await db.delayed.started.future;
    expect(feed.busy, false);
    expect(feed.displayedMediaId, feed.currentMediaId);
    await feed.player!.seekTo(const Duration(seconds: 7));
    await feed.player!.pause();
    await Future<void>.delayed(Duration.zero);
    expect(feed.position, const Duration(seconds: 7));
    expect(feed.isPlaying, false);
    db.delayed.release.complete();
    await opening;
  });

  test('上一条播放记录还在写盘时，不拖动也能停声并连续翻页', () async {
    final first = feed.queue.nextId!;
    db.delayed.delay = true;
    final opening = feed.next();
    try {
      await db.delayed.started.future.timeout(const Duration(seconds: 2));
      expect(feed.displayedMediaId, first);
      final old = feed.player! as HeldFrameSeekPlayer;
      final pauseCalls = old.pauseCalls;
      final target = feed.queue.nextId!;

      await feed.next().timeout(const Duration(seconds: 2));
      expect(old.pauseCalls, greaterThan(pauseCalls));
      expect(db.delayed.release.isCompleted, false);
      expect(feed.displayedMediaId, target);
      expect(feed.isPlaying, true);
      expect(feed.error, isNull);

      db.delayed.release.complete();
      await feed.settled;
      final session = (await db.sessionDao.getLatestSession())!;
      expect((jsonDecode(session.queue) as List)[session.currentIndex], target);
      expect((await db.stateDao.getState(first))?.playCount, 1);
      expect((await db.stateDao.getState(target))?.playCount, 1);
    } finally {
      if (!db.delayed.release.isCompleted) db.delayed.release.complete();
      await opening;
    }
  });

  for (final failures in [1, 2]) {
    test('暂停超时只尝试一次并保留同一翻页目标（$failures 次）', () async {
      final active = feed.player! as HeldFrameSeekPlayer;
      final pauseCalls = active.pauseCalls;
      final target = feed.queue.nextId!;
      active.pauseFailures = failures;

      await feed.next();
      expect(active.pauseCalls, pauseCalls + 1);
      expect(feed.busy, false);
      expect(feed.currentMediaId, target);
      expect(feed.displayedMediaId, isNull);
      expect(feed.error, contains('暂停上一条视频失败'));
      expect(feed.error, contains('模拟原生暂停超时'));
      expect(feed.lastPlaybackError, feed.error);
      expect(feed.errorLog.entries.first['message'], feed.error);

      if (failures == 2) {
        await feed.retry();
        expect(active.pauseCalls, pauseCalls + 2);
        expect(feed.currentMediaId, target);
        expect(feed.displayedMediaId, isNull);
      }
      await feed.retry();
      expect(feed.displayedMediaId, target);
      expect(feed.error, isNull);
    });
  }

  test('原生退出请求保存进度但不拆除仍然挂载的播放器', () async {
    final id = feed.displayedMediaId!;
    final active = feed.player! as HeldFrameSeekPlayer;
    feed.startScrub();
    await active.seekTo(const Duration(seconds: 4));
    await Future<void>.delayed(Duration.zero);
    expect((await db.stateDao.getState(id))?.lastPosition ?? 0, 0);
    final pauses = active.pauseCalls;

    await feed.checkpointForExit();

    expect((await db.stateDao.getState(id))?.lastPosition, 4000);
    expect(active.pauseCalls, pauses);
    expect(active.disposals, 0);
    expect(active.isPlaying, true);
  });

  test('暂停失败时仍保存进度、排空会话并各释放一次', () async {
    db.delayed.delay = true;
    await feed.next();
    await db.delayed.started.future.timeout(const Duration(seconds: 2));
    final id = feed.displayedMediaId!;
    final active = feed.player! as HeldFrameSeekPlayer;
    final spare = feed.pool.nextPlayer! as HeldFrameSeekPlayer;
    try {
      // 拖动中收到的位置事件不写盘，关闭时须从播放器读取。
      feed.startScrub();
      await active.seekTo(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      expect((await db.stateDao.getState(id))?.lastPosition ?? 0, 0);
      final failure = TimeoutException('关闭时模拟原生暂停超时');
      active.closePauseFailure = failure;
      final pauses = active.pauseCalls;
      int? positionAtDisposal;
      int? sessionIdAtDisposal;
      active.onDispose = () async {
        positionAtDisposal = (await db.stateDao.getState(id))?.lastPosition;
        final session = (await db.sessionDao.getLatestSession())!;
        sessionIdAtDisposal =
            (jsonDecode(session.queue) as List)[session.currentIndex] as int;
      };
      final closing = feed.close();
      final expectedFailure = expectLater(closing, throwsA(same(failure)));
      checkedClose = expectedFailure;
      expect(feed.close(), same(closing));
      await active.closePauseAttempted.future.timeout(
        const Duration(seconds: 2),
      );
      expect(active.disposals, 0);
      db.delayed.release.complete();
      await expectedFailure;
      expect(active.pauseCalls, pauses + 1);
      expect(active.disposals, 1);
      expect(spare.disposals, 1);
      expect(feed.pool.players, isEmpty);
      expect(positionAtDisposal, 3000);
      expect(sessionIdAtDisposal, id);
    } finally {
      if (!db.delayed.release.isCompleted) db.delayed.release.complete();
    }
  });

  test('文件解析超时也清理交接状态，旧视频停声且可以重试', () async {
    final old = feed.player!;
    final target = feed.queue.nextId;
    sources.fail = true;
    await feed.next();
    expect(old.isPlaying, false);
    expect(feed.busy, false);
    expect(feed.isPlaying, false);
    expect(feed.currentMediaId, target);
    expect(feed.error, contains('TimeoutException'));
    sources.fail = false;
    await feed.retry();
    expect(feed.error, isNull);
    expect(feed.displayedMediaId, target);
    expect(feed.isPlaying, true);
  });

  test('滑动切片不等待已经提交的松手定位确认', () async {
    final old = feed.player! as HeldFrameSeekPlayer;
    final oldId = feed.currentMediaId!;
    final target = feed.queue.nextId!;
    const blocked = Duration(seconds: 25);
    old.blockAt = blocked;
    feed.startScrub();
    feed.scrubTo(const Duration(seconds: 10));
    feed.scrubTo(const Duration(seconds: 20));
    expect(old.seeks, isEmpty);
    final finish = feed.endScrub(blocked);
    try {
      await old.started.future.timeout(const Duration(seconds: 2));
      expect(old.isPlaying, true);
      await feed.next().timeout(const Duration(seconds: 2));
      expect(old.cancelled, true);
      expect(old.frame.isCompleted, false);
      expect(old.isPlaying, false);
      expect(old.seeks, [blocked]);
      expect(feed.displayedMediaId, target);
      expect(feed.player!.position, Duration.zero);
      expect(feed.error, isNull);
      expect(
        (await db.stateDao.getState(oldId))?.lastPosition,
        blocked.inMilliseconds,
      );
    } finally {
      old.frame.complete();
      await finish;
    }
    expect(feed.displayedMediaId, target);
    expect(feed.player!.position, Duration.zero);
  });

  test('暂停丢弃快速连点中尚未提交的定位，并取消旧画面确认', () async {
    final old = feed.player! as HeldFrameSeekPlayer;
    const blocked = Duration(seconds: 15);
    old.blockAt = blocked;
    final first = feed.seekFromProgressBar(blocked);
    await old.started.future.timeout(const Duration(seconds: 2));
    final taps = [
      for (final seconds in [10, 30, 20, 40])
        feed.seekFromProgressBar(Duration(seconds: seconds)),
    ];
    try {
      await feed.togglePlayPause().timeout(const Duration(seconds: 2));
      await Future.wait([first, ...taps]);
      expect(old.cancelled, isTrue);
      expect(old.frame.isCompleted, isFalse);
      expect(old.isPlaying, isFalse);
      expect(old.seeks, [blocked]);
    } finally {
      old.frame.complete();
    }
  });

  test('旧定位还在解码时，快速连点只保留一个新目标', () async {
    final active = feed.player! as HeldFrameSeekPlayer;
    const firstTarget = Duration(seconds: 15);
    active.blockAt = firstTarget;
    final first = feed.seekFromProgressBar(firstTarget);
    await active.started.future.timeout(const Duration(seconds: 2));
    final queued = [
      for (final seconds in [12, 27, 16, 34])
        feed.seekFromProgressBar(Duration(seconds: seconds)),
    ];
    try {
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(active.seeks, [firstTarget]);
      expect(active.cancelled, isFalse);
    } finally {
      active.frame.complete();
    }
    await Future.wait([first, ...queued]).timeout(const Duration(seconds: 2));
    expect(active.seeks, [firstTarget, const Duration(seconds: 34)]);
  });

  for (final advances in [true, false]) {
    test('翻页动画暂缓待发定位，确认翻页则丢弃，回弹则补发（$advances）', () async {
      final active = feed.player! as HeldFrameSeekPlayer;
      final original = feed.displayedMediaId;
      final next = feed.queue.nextId;
      const target = Duration(seconds: 22);
      final seek = feed.seekFromProgressBar(target);
      final resume = feed.holdSeekForSwitch();
      try {
        await Future<void>.delayed(const Duration(milliseconds: 160));
        expect(active.seeks, isEmpty);
        if (advances) await feed.next();
      } finally {
        resume();
      }
      await seek.timeout(const Duration(seconds: 2));
      expect(active.seeks, advances ? isEmpty : [target]);
      expect(feed.displayedMediaId, advances ? next : original);
    });
  }

  test('快速连点只提交最后位置', () async {
    final active = feed.player! as HeldFrameSeekPlayer;
    final seeks = [
      for (final seconds in [12, 27, 16, 34])
        feed.seekFromProgressBar(Duration(seconds: seconds)),
    ];
    await Future.wait(seeks).timeout(const Duration(seconds: 2));
    expect(active.seeks, [const Duration(seconds: 34)]);
    expect(feed.position, const Duration(seconds: 34));
  });

  test('松手定位的存档写入挂起时，暂停仍先停止声音', () async {
    final old = feed.player! as HeldFrameSeekPlayer;
    db.delayed.delayPosition = true;
    const last = Duration(seconds: 24);
    feed.startScrub();
    feed.scrubTo(last);
    final finish = feed.endScrub();
    Future<void>? pause;
    try {
      await db.delayed.positionStarted.future.timeout(
        const Duration(seconds: 2),
      );
      final paused = old.playingStream.firstWhere((playing) => !playing);
      pause = feed.togglePlayPause();
      await paused.timeout(const Duration(seconds: 2));
      expect(old.isPlaying, isFalse);
      expect(old.seeks, [last]);
    } finally {
      db.delayed.positionRelease.complete();
      await finish;
      await pause;
    }
  });

  test('翻页保存旧进度时先停止旧声音', () async {
    final old = feed.player!;
    db.delayed.delayPosition = true;
    final opening = feed.next();
    try {
      await db.delayed.positionStarted.future.timeout(
        const Duration(seconds: 2),
      );
      expect(old.isPlaying, false);
    } finally {
      db.delayed.delayPosition = false;
      db.delayed.positionRelease.complete();
      await opening;
    }
    expect(feed.displayedMediaId, feed.currentMediaId);
  });

  test('同一个视频重复发送完成事件只前进一条', () async {
    final target = feed.queue.nextId;
    final old = feed.player as FakePlayerService;
    old.complete();
    old.complete();
    await Future<void>.delayed(Duration.zero);
    await feed.settled;
    expect(feed.currentMediaId, target);
  });

  test('解析路径很慢时显示加载反馈且停止旧声音', () async {
    sources.gate = Completer<void>();
    final previous = feed.player!;
    final opening = feed.next();
    try {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(feed.busy, true);
      expect(previous.isPlaying, false);
    } finally {
      sources.gate!.complete();
      sources.gate = null;
      await opening;
    }
    expect(feed.busy, false);
    expect(feed.isPlaying, true);
  });
}

class DelayedDatabase extends AppDatabase {
  DelayedDatabase() : super.forTesting(NativeDatabase.memory());
  late final delayed = DelayedStateDao(this);
  @override
  StateDao get stateDao => delayed;
}

class DelayedStateDao extends StateDao {
  DelayedStateDao(super.db);
  bool delay = false;
  bool delayPosition = false;
  final positionStarted = Completer<void>();
  final positionRelease = Completer<void>();

  @override
  Future<void> updatePosition(int mediaId, int position) async {
    if (delayPosition) {
      if (!positionStarted.isCompleted) positionStarted.complete();
      await positionRelease.future;
    }
    await super.updatePosition(mediaId, position);
  }

  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> incrementPlayCount(int mediaId) async {
    if (delay) {
      if (!started.isCompleted) started.complete();
      await release.future;
    }
    await super.incrementPlayCount(mediaId);
  }
}

class FailingResolver extends SourceManager {
  FailingResolver({super.store});
  bool fail = false;
  Completer<void>? gate;
  @override
  Future<String?> resolveMediaPath(Media media) async {
    if (fail) throw TimeoutException('模拟文件解析超时');
    await gate?.future;
    return super.resolveMediaPath(media);
  }
}

class HeldFrameSeekPlayer extends FakePlayerService
    implements ScrubSeekControl {
  Duration? blockAt;
  final seeks = <Duration>[];
  final started = Completer<void>();
  final frame = Completer<void>();
  final _cancel = Completer<void>();

  bool get cancelled => _cancel.isCompleted;
  int pauseCalls = 0;
  int pauseFailures = 0;
  Object? closePauseFailure;
  final closePauseAttempted = Completer<void>();
  int disposals = 0;
  Future<void> Function()? onDispose;

  @override
  Future<void> dispose() async {
    disposals++;
    await onDispose?.call();
    await super.dispose();
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    if (closePauseFailure case final failure?) {
      closePauseAttempted.complete();
      throw failure;
    }
    if (pauseFailures > 0) {
      pauseFailures--;
      throw TimeoutException('模拟原生暂停超时');
    }
    await super.pause();
  }

  @override
  Future<void> seekForScrub(Duration position) async {
    seeks.add(position);
    await seekTo(position); // 命令已确认，只有旧画面的确认挂起。
    if (position != blockAt) return;
    started.complete();
    await Future.any<void>([frame.future, _cancel.future]);
  }

  @override
  void cancelScrubConfirmation() {
    if (started.isCompleted && !cancelled) _cancel.complete();
  }
}
