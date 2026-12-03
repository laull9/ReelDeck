part of 'feed_controller.dart';

extension FeedSeeking on FeedController {
  Future<void> seekTo(Duration value) => _queueSeek(value);

  Future<void> seekFromProgressBar(Duration value) =>
      _queueSeek(value, debounce: true);

  void startScrub() {
    if (_opening || busy || _path == null) return;
    _leaveScrub(cancelConfirmation: false);
    _isScrubbing = true;
    _scrubTarget = position;
  }

  void scrubTo(Duration target) {
    if (!_isScrubbing || _path == null) return;
    final clamped = Duration(
      milliseconds: target.inMilliseconds.clamp(0, duration.inMilliseconds),
    );
    _scrubTarget = clamped;
    if (imageBytes == null) {
      position = clamped;
      _notify();
    }
  }

  Future<void> endScrub([Duration? finalTarget]) => _finishScrub(finalTarget);

  void cancelScrub() {
    if (!_isScrubbing) return;
    _leaveScrub();
    _notify();
  }

  void seekForward({Duration amount = const Duration(seconds: 5)}) =>
      seekTo(position + amount);

  void seekBackward({Duration amount = const Duration(seconds: 5)}) =>
      seekTo(position - amount);

  void _leaveScrub({bool cancelConfirmation = true}) {
    // 暂停与切片优先：丢弃未发出的定位，只取消已发命令的画面确认。
    if (imageBytes == null &&
        (_isScrubbing || _queuedSeek != null || _seekInProgress)) {
      position = player?.position ?? position;
    }
    _scrubGeneration++;
    _isScrubbing = false;
    _scrubTarget = null;
    _seekTimer?.cancel();
    _seekTimer = null;
    _queuedSeek?.$2.complete();
    _queuedSeek = null;
    if (player case final ScrubSeekControl active when cancelConfirmation) {
      active.cancelScrubConfirmation();
    }
  }

  Future<void> _queueSeek(Duration target, {bool debounce = false}) {
    if (_disposed || _opening || busy || _path == null) return Future.value();
    final clamped = Duration(
      milliseconds: target.inMilliseconds.clamp(0, duration.inMilliseconds),
    );
    final done = Completer<void>();
    _queuedSeek?.$2.complete();
    _queuedSeek = (clamped, done);
    if (imageBytes == null) {
      position = clamped;
      _notify();
    }
    _seekTimer?.cancel();
    _seekTimer = null;
    if (debounce && imageBytes == null) {
      // 连点只提交最后一次，避免高压解码反复重启。
      _seekTimer = Timer(const Duration(milliseconds: 120), () {
        _seekTimer = null;
        _dispatchSeek();
      });
    } else {
      _dispatchSeek();
    }
    return done.future;
  }

  /// 暂缓尚未发送的定位。实际翻页会清掉它，回弹则继续定位。
  void Function() holdSeekForSwitch() {
    final token = _seekSwitchHold = Object();
    return () {
      if (!identical(_seekSwitchHold, token)) return;
      _seekSwitchHold = null;
      _dispatchSeek();
    };
  }

  void _dispatchSeek() {
    if (_disposed ||
        _seekInProgress ||
        _seekSwitchHold != null ||
        _seekTimer != null ||
        _queuedSeek == null) {
      return;
    }
    _seekInProgress = true;
    unawaited(
      _run(() async {
        // 动画也可能在命令加入串行队列之后、真正发送之前开始。
        if (_seekSwitchHold != null ||
            _seekTimer != null ||
            _queuedSeek == null) {
          return;
        }
        final (target, done) = _queuedSeek!;
        _queuedSeek = null;
        final active = player;
        final generation = _scrubGeneration;
        final media = _openedMediaId;
        bool stillCurrent() =>
            !_disposed &&
            _scrubGeneration == generation &&
            _openedMediaId == media &&
            currentMediaId == media &&
            identical(player, active) &&
            _path != null &&
            _queuedSeek == null;
        Future<void>? saved;
        try {
          if (!stillCurrent()) return;
          if (imageBytes == null && active != null) {
            if (active case final ScrubSeekControl scrub) {
              await scrub.seekForScrub(target);
            } else {
              await active.seekTo(target);
            }
          }
          if (!stillCurrent()) return;
          position = target;
          _completed = false;
          // 写盘继续按媒体 ID 排队，但不占住播放器操作队列。
          saved = _savePosition(target);
        } catch (e) {
          if (stillCurrent()) {
            position = active?.position ?? position;
            error = '跳转失败：$e';
          }
        } finally {
          if (saved case final write?) {
            unawaited(write.whenComplete(done.complete));
          } else {
            done.complete();
          }
        }
      }).whenComplete(() {
        _seekInProgress = false;
        _dispatchSeek();
      }),
    );
  }

  Future<void> _finishScrub(Duration? finalTarget) {
    if (!_isScrubbing) return Future.value();
    _isScrubbing = false;
    final target = finalTarget ?? _scrubTarget ?? position;
    _scrubTarget = null;
    return _queueSeek(target);
  }
}
