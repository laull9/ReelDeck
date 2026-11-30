// flutter test --no-pub scripts/native_decode_test.dart
// REELDECK_LIBMPV 可指定库路径；macOS 使用 run_native_decode_test.py 准备依赖。
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:reel_deck/player/native_properties.dart';
import 'package:reel_deck/player/playback_errors.dart';
import 'package:reel_deck/player/playback_ready.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized(libmpv: Platform.environment['REELDECK_LIBMPV']);
  final folder = Directory('build/decode-stress').absolute;

  test('真实 libmpv：4K60 双播放器软解、定位与界面 isolate 心跳', () async {
    final players = [Player(), Player()];
    final properties = [
      for (final player in players)
        NativeProperties(player.platform as NativePlayer),
    ];
    final watch = Stopwatch()..start();
    var lastTick = Duration.zero;
    var longestGap = Duration.zero;
    var ticks = 0;
    final heartbeat = Timer.periodic(const Duration(milliseconds: 20), (_) {
      final now = watch.elapsed;
      final gap = now - lastTick;
      if (gap > longestGap) longestGap = gap;
      lastTick = now;
      ticks++;
    });
    try {
      for (final props in properties) {
        await props.set('vid', 'auto');
        await props.set('hwdec', 'no');
        await props.set('ao', 'null');
        await props.set('hr-seek', 'yes');
        await props.set('hr-seek-framedrop', 'yes');
        await props.set('vd-lavc-threads', '4');
        expect(await props.get('hwdec'), 'no');
      }
      for (var round = 0; round < 3; round++) {
        await Future.wait([
          for (var i = 0; i < players.length; i++)
            () async {
              final name = i == 0 ? 'h264-4k60' : 'hevc-4k60-10bit';
              await players[i].open(
                Media(
                  '${folder.path}/$name.mp4',
                  start: const Duration(seconds: 2),
                ),
                play: false,
              );
              try {
                await waitForPlaybackReady(
                  getProperty: properties[i].get,
                  position: const Duration(seconds: 2),
                );
              } catch (_) {
                for (final name in [
                  'seeking',
                  'vo-configured',
                  'time-pos',
                  'vid',
                ]) {
                  // ignore: avoid_print
                  print('NATIVE $i $name=${await properties[i].get(name)}');
                }
                rethrow;
              }
              await players[i].play();
            }(),
        ]).timeout(const Duration(seconds: 25));
        await Future<void>.delayed(const Duration(seconds: 2));
        for (var i = 0; i < players.length; i++) {
          expect(
            players[i].state.position,
            greaterThan(const Duration(seconds: 2)),
          );
          const target = Duration(milliseconds: 3123);
          await players[i].seek(target);
          await waitForPlaybackReady(
            getProperty: properties[i].get,
            position: target,
            playbackRate: 1,
          );
          await players[i].pause();
          expect(players[i].state.playing, false);
        }
      }
      expect(ticks, greaterThan(100));
      expect(longestGap, lessThan(const Duration(seconds: 1)));
      // ignore: avoid_print
      print(
        'NATIVE 4K60 PASS ticks=$ticks maxGap=${longestGap.inMilliseconds}ms',
      );
    } finally {
      heartbeat.cancel();
      for (var i = 0; i < players.length; i++) {
        await properties[i].close();
        await players[i].dispose();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('真实 libmpv：正常起播后穿过第 3 秒坏点，恢复视频并切换下一条', () async {
    final frames = await Directory.systemTemp.createTemp('reeldeck-frames');
    final player = Player(
      configuration: const PlayerConfiguration(vo: 'image'),
    );
    final props = NativeProperties(player.platform as NativePlayer);
    final errors = <PlayerLog>[];
    Duration? firstFaultAt;
    final subscription = player.stream.log.listen((log) {
      final decoder =
          log.prefix == 'vd' ||
          log.prefix == 'ad' ||
          log.prefix.startsWith('ffmpeg/video');
      if (isFatalPlaybackLog(log) || (log.level == 'error' && decoder)) {
        errors.add(log);
        firstFaultAt ??= player.state.position;
      }
    });
    Future<void> waitFor(bool Function() condition, String phase) async {
      final limit = Stopwatch()..start();
      while (!condition() && limit.elapsed < const Duration(seconds: 20)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(condition(), true, reason: '$phase：当前位置 ${player.state.position}');
    }

    try {
      await props.set('vid', 'auto');
      await props.set('hwdec', 'no');
      await props.set('ao', 'null');
      await props.set('cache-on-disk', 'no');
      await props.set('vo-image-outdir', frames.path);
      await props.set('vo-image-format', 'png');
      final broken = File('${folder.path}/midstream-corrupt.mp4');
      final clean = File('${folder.path}/midstream-clean.mp4');
      final brokenBytes = await broken.readAsBytes();
      final cleanBytes = await clean.readAsBytes();
      expect(brokenBytes.length, cleanBytes.length);
      expect(listEquals(brokenBytes, cleanBytes), false, reason: '损坏样本不能是原文件');
      await player.open(Media(broken.path));
      await waitFor(() => player.state.position > Duration.zero, '必须先有正常播放');
      expect(errors, isEmpty, reason: '开头必须可以正常播放');
      // PNG 输出速度受机器影响，以媒体进度而非挂钟判断是否穿过坏点。
      await waitFor(
        () => player.state.position >= const Duration(seconds: 6),
        '损坏区之后必须继续播放',
      );
      final before = await frames.list().length;
      await waitFor(
        () => player.state.position >= const Duration(seconds: 7),
        '损坏区之后必须继续输出实际视频帧',
      );
      final after = await frames.list().length;
      // 部分 libmpv/FFmpeg 组合只把坏帧详细信息写到 stderr；
      // 应用必须能输出后续帧，且捕获到的日志不得报告致命播放错误。
      expect(
        errors.where(isFatalPlaybackLog),
        isEmpty,
        reason: '坏帧后的有效视频仍可播放，不能直接当作致命错误',
      );
      expect(before, greaterThan(0));
      expect(after, greaterThan(before), reason: '第 6–7 秒必须继续输出实际视频帧');
      await player.pause().timeout(const Duration(seconds: 3));
      expect(player.state.playing, false);
      await player.open(Media(clean.path));
      await waitFor(
        () => player.state.position > Duration.zero,
        '下一条正常视频必须开始播放',
      );
      expect(player.state.position, lessThan(const Duration(seconds: 2)));
      // ignore: avoid_print
      print(
        'MIDSTREAM PASS firstFault=$firstFaultAt '
        'errors=${errors.length} recoveredFrames=$before->$after',
      );
    } finally {
      await subscription.cancel();
      await props.close();
      await player.dispose();
      await frames.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(seconds: 85)));

  test('真实 libmpv：损坏文件后仍可打开正常文件并推进进度', () async {
    final player = Player();
    final props = NativeProperties(player.platform as NativePlayer);
    final fatal = <PlayerLog>[];
    final subscription = player.stream.log
        .where(isFatalPlaybackLog)
        .listen(fatal.add);
    try {
      await props.set('vid', 'auto');
      await props.set('hwdec', 'no');
      await props.set('ao', 'null');
      await props.set('vd-lavc-threads', '4');
      for (final name in ['invalid', 'truncated', 'damaged-frames']) {
        await player.open(Media('${folder.path}/$name.mp4'));
        await Future<void>.delayed(const Duration(seconds: 2));
        await player.pause().timeout(const Duration(seconds: 12));
        await player.open(Media('${folder.path}/h264-4k60.mp4'));
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(player.state.position, greaterThan(Duration.zero));
      }
      expect(fatal, isNotEmpty, reason: '无效容器必须产生致命错误');
    } finally {
      await subscription.cancel();
      await props.close();
      await player.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));
}
