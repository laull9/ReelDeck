part of 'feed_controller.dart';

extension FeedPlayback on FeedController {
  /// 窗口仍在渲染时只存档，不提前销毁播放器纹理。
  Future<void> checkpointForExit() {
    _leaveScrub();
    return _run(() async {
      await _savePosition();
      await _sessionWrites;
    });
  }

  void _leaveScrub() {
    // 请求入队前撤销旧定位，避免 endScrub 阻塞播放器交接。
    _scrubGeneration++;
    _isScrubbing = false;
    _scrubTarget = null;
    if (player case final ScrubSeekControl active) {
      active.cancelScrubConfirmation();
    }
  }

  Future<void> _seekForScrub(PlayerService active, Duration target) {
    if (active case final ScrubSeekControl scrub) {
      return scrub.seekForScrub(target);
    }
    return active.seekTo(target);
  }

  Future<void> _trackScrubSeek(PlayerService active, Duration target) {
    _seekInProgress = true;
    final task = Future<void>.sync(() => _seekForScrub(active, target))
        .whenComplete(() {
          _seekInProgress = false;
          if (_isScrubbing && identical(player, active)) {
            _dispatchThrottledSeek();
          }
        });
    // 翻页可以等实际命令退场，旧定位失败不能中断新视频。
    _scrubSeek = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  void _dispatchThrottledSeek() {
    final active = player;
    final target = _scrubTarget;
    if (_seekInProgress || target == null || _path == null || active == null) {
      return;
    }
    final generation = _scrubGeneration;
    _scrubTarget = null;
    unawaited(
      _trackScrubSeek(active, target).catchError((Object e) {
        if (_scrubGeneration == generation && identical(player, active)) {
          error = '跳转失败：$e';
        }
      }),
    );
  }

  Future<void> _finishScrub(Duration? finalTarget) {
    if (!_isScrubbing) return Future.value();
    _isScrubbing = false;
    final active = player;
    final media = _openedMediaId;
    final generation = _scrubGeneration;
    final target = finalTarget ?? _scrubTarget ?? position;
    _scrubTarget = null;

    bool stillCurrent() =>
        _scrubGeneration == generation &&
        _openedMediaId == media &&
        identical(player, active) &&
        _path != null;

    return _run(() async {
      if (!stillCurrent()) return;
      await _scrubSeek;
      if (!stillCurrent()) return;
      final clamped = Duration(
        milliseconds: target.inMilliseconds.clamp(0, duration.inMilliseconds),
      );
      try {
        if (imageBytes == null && active != null) {
          await _trackScrubSeek(active, clamped);
        }
      } catch (_) {
        if (stillCurrent()) rethrow;
        return;
      }
      if (!stillCurrent()) return;
      position = clamped;
      _completed = false;
      await _savePosition(clamped);
    });
  }

  Future<Duration> _resumePosition(int id) async {
    if (!settings.rememberPosition) return Duration.zero;
    final state = await store?.db.stateDao.getState(id);
    return Duration(milliseconds: (state?.lastPosition ?? 0).clamp(0, 1 << 53));
  }

  Future<void> _writePosition(int id, Duration value) {
    _positionWrites = _positionWrites
        .then((_) async {
          // 移除目录会删除媒体记录，忽略已删除视频的迟到事件。
          if (_media.containsKey(id)) {
            await store?.db.stateDao.updatePosition(id, value.inMilliseconds);
          }
        })
        .catchError((Object e) {
          error = '保存进度失败：$e';
        });
    return _positionWrites;
  }

  Future<void> _savePosition([Duration? target]) async {
    final id = _openedMediaId;
    if (id == null || _path == null || store == null) return;
    final value = _completed
        ? Duration.zero
        : target ??
              (imageBytes != null ? position : player?.position ?? position);
    await _writePosition(id, value);
  }

  Future<void> _unbind() async {
    _imageClock?.cancel();
    _imageClock = null;
    _stallClock?.cancel();
    _stallClock = null;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
  }

  void _bind() {
    final active = player;
    final id = _openedMediaId;
    if (active == null || id == null) return;
    _subscriptions.addAll([
      active.positionStream.listen((value) {
        if (_disposed ||
            busy ||
            _opening ||
            _isScrubbing ||
            _openedMediaId != id ||
            currentMediaId != id) {
          return;
        }
        position = value;
        // 写入时捕获视频 ID 和位置，排队后也不会写到下一条视频。
        final bucket = value.inSeconds ~/ 5;
        if (bucket != _positionSaved) {
          _positionSaved = bucket;
          final saved = _completed ? Duration.zero : value;
          unawaited(_writePosition(id, saved));
        }
        final displayBucket = value.inMilliseconds ~/ 200;
        if (displayBucket != _positionNotified) {
          _positionNotified = displayBucket;
          _notify();
        }
      }),
      active.durationStream.listen((value) {
        if (busy || _opening) return;
        duration = value;
        _notify();
      }),
      active.playingStream.listen((value) {
        if (busy || _opening) return;
        _playing = value;
        _notify();
      }),
      active.completedStream.listen((done) {
        // 打开期间也接受新视频自己的结束事件；旧视频的事件靠身份过滤。
        if (!done ||
            _completed ||
            _openedMediaId != id ||
            currentMediaId != id) {
          return;
        }
        _completed = true;
        _run(() async {
          if (currentMediaId == id) await _advance();
        });
      }),
    ]);
    _watchStall(active, id);
    var recoveryQueued = false;
    if (active is MediaKitPlayerService) {
      _subscriptions.add(
        active.errors.listen((message) {
          if (busy ||
              _opening ||
              recoveryQueued ||
              _openedMediaId != id ||
              currentMediaId != id) {
            return;
          }
          recoveryQueued = true;
          _run(() async {
            if (_openedMediaId != id ||
                currentMediaId != id ||
                !identical(player, active)) {
              return;
            }
            await _recover('无法播放 $currentFileName：$message');
          });
        }),
      );
    }
  }

  /// 损坏帧或解码跟不上时进度不再前进，超时后按损坏文件处理并跳过。
  void _watchStall(PlayerService active, int id) {
    var last = active.position;
    var ticks = 0;
    _stallClock = Timer.periodic(stallTimeout ~/ 5, (_) {
      if (_disposed ||
          busy ||
          _opening ||
          _seekInProgress ||
          _isScrubbing ||
          _openedMediaId != id ||
          !identical(player, active) ||
          !active.isPlaying ||
          active.position != last) {
        last = active.position;
        ticks = 0;
        return;
      }
      // 外置盘或网络缓冲给三倍时间，仍不动再判定为停滞。
      final buffering = active is MediaKitPlayerService && active.isBuffering;
      if (++ticks < (buffering ? 15 : 5)) return;
      _stallClock?.cancel();
      _run(() async {
        if (_openedMediaId != id || !identical(player, active)) return;
        await _recover('无法播放 $currentFileName：解码停滞');
      });
    });
  }

  Future<void> _recover(String message, {bool skip = true}) async {
    try {
      await _unbind();
      await player?.pause();
    } catch (e) {
      _reportPlaybackFailure('$message\n暂停播放器失败：$e');
      return;
    }
    _playing = false;
    lastPlaybackError = message;
    errorLog.add(message, currentFileName);
    final media = currentMedia;
    if (skip &&
        media != null &&
        await sourceManager?.isAvailable(media) == true) {
      _failed.add(media.id);
      _reconcileQueue();
      if (queue.currentId != null) {
        await _open();
        return;
      }
    }
    _showPlaybackFailure(message);
  }

  void _showPlaybackFailure(String message) {
    error = message;
    _playing = false;
    _path = null;
    _openedMediaId = null;
    _queueSessionSave();
  }

  void _reportPlaybackFailure(String message) {
    lastPlaybackError = message;
    errorLog.add(message, currentFileName);
    _showPlaybackFailure(message);
  }

  Future<void> _open({bool saveOutgoingPosition = false}) async {
    _opening = true;
    _leaveScrub();
    error = null;
    // 快速命中缓存时不闪加载圈；暂停、文件解析等慢阶段也必须有可见反馈。
    final loading = Timer(const Duration(milliseconds: 150), () {
      if (_opening && !_disposed) {
        busy = true;
        _notify();
      }
    });
    try {
      // 在任何预加载、文件解析或 seek 等待之前停止离场视频。
      await _unbind();
      final outgoingName = _media[_openedMediaId]?.fileName;
      try {
        await player?.pause();
      } catch (e) {
        // 原生命令超时不等于取消；本次交接不再重发暂停或推进目标。
        if (saveOutgoingPosition) unawaited(_savePosition());
        _reportPlaybackFailure(
          '暂停上一条视频失败（${outgoingName ?? '播放器'}），'
          '未切换到 $currentFileName：$e',
        );
        return;
      }
      _playing = false;
      if (saveOutgoingPosition) await _savePosition();
      await _openMedia();
    } catch (e) {
      await _recover('视频打开失败：$e', skip: e is! TimeoutException);
    } finally {
      loading.cancel();
      _opening = false;
      busy = false;
      _notify();
    }
  }

  Future<void> _openMedia() async {
    // 滑到正在预加载的目标时接管同一任务，避免取消后再次解码。
    // 损坏或高码率视频可能等满超时，等待期间显示加载提示。
    if (_preloadMediaId == currentMediaId) {
      if (_preloading) {
        busy = true;
        _notify();
      }
      await _preloadTask.timeout(const Duration(seconds: 12));
    }
    _preloadGeneration++;
    _pauseImage();
    imageBytes = null;
    await _scrubSeek;
    error = null;

    final media = currentMedia;
    if (media == null) {
      busy = false;
      _path = null;
      _openedMediaId = null;
      _playing = false;
      _completed = false;
      position = duration = Duration.zero;
      _positionSaved = _positionNotified = -1;
      _notify();
      await _unbind();
      await player?.pause();
      _queueSessionSave();
      return;
    }

    final resolved = await sourceManager
        ?.resolveMediaPath(media)
        .timeout(const Duration(seconds: 12));
    if (resolved == null) {
      await _recover('视频或目录无法访问，请连接磁盘后重试，或重新授权目录。');
      return;
    }
    // 预加载已确认文件损坏时直接跳过；超时可能只是后台软解太慢，前台再试一次。
    final preloadError = _preloadErrors.remove(media.id);
    if (preloadError != null && preloadError is! TimeoutException) {
      await _recover('视频打开失败：$preloadError');
      return;
    }

    final start = await _resumePosition(media.id);
    final isPreloadedNext = !isImage && pool.hasPreloadedNext(resolved, start);
    final isPreloadedPrev =
        !isImage && pool.hasPreloadedPrevious(resolved, start);
    final isPreloaded = isPreloadedNext || isPreloadedPrev;

    if (!isPreloaded) {
      busy = true;
      _path = null;
      _openedMediaId = null;
      _playing = false;
      _completed = false;
      position = duration = Duration.zero;
      _positionSaved = _positionNotified = -1;
      _notify();
    }

    await _unbind();

    try {
      if (player is MediaKitPlayerService) {
        await (player as MediaKitPlayerService).setDecoderMode(
          settings.decoderMode,
        );
        await (player as MediaKitPlayerService).setDriveOptimization(
          settings.externalDriveOptimization,
        );
      }
      if (isImage) {
        await _openImage(media, resolved, start);
      } else if (isPreloadedNext) {
        await pool.swapToNext();
      } else if (isPreloadedPrev) {
        await pool.swapToPrevious();
      } else {
        await player?.open(resolved, start: start);
      }
      _path = resolved;
      _openedMediaId = media.id;
      if (imageBytes == null) {
        if (!settings.rememberPosition &&
            (player?.position ?? Duration.zero) > Duration.zero) {
          await player?.seekTo(Duration.zero);
        }
        position = player?.position ?? start;
        duration = player?.duration ?? Duration.zero;
        _positionSaved = position.inSeconds ~/ 5;
        _completed = false;
        _bind();
        if (isPreloaded && player is MediaKitPlayerService) {
          // Android 后台软解先准备首帧，交接释放旧硬解后再启用前台硬解。
          await (player as MediaKitPlayerService).setDecoderMode(
            settings.decoderMode,
          );
        }
        await player?.setVolume(muted ? 0 : settings.defaultVolume);
        if (settings.autoplay) await player?.play();
        _playing = player?.isPlaying ?? false;
      } else {
        _playing = settings.autoplay;
        _startImageClock();
      }
      // 播放一旦启动就发布画面与进度；数据库收尾不能屏蔽播放器事件。
      _opening = false;
      busy = false;
      _notify();
      // 当前视频一开始播放就准备下一条，不等待会话写盘。
      _preloadNeighbors();
      _queueSessionSave(playedMediaId: media.id);
    } finally {
      busy = false;
    }
  }

  void _preloadNeighbors() {
    if (!pool.preloadEnabled ||
        !settings.preloadNext ||
        isImage ||
        error != null) {
      return;
    }
    final generation = _preloadGeneration;
    final nextId =
        queue.nextId ??
        (settings.loopQueue
            ? queue.prepareNextRound(reshuffle: _shuffleRound)
            : null);
    final next = _media[nextId];
    if (next != null &&
        !SourceScanner.imageExtensions.contains(next.extension)) {
      _preloadMediaId = next.id;
      _preloading = true;
      late final Future<void> task;
      _preloadTask = task = () async {
        try {
          final nextPath = await sourceManager
              ?.resolveMediaPath(next)
              .timeout(const Duration(seconds: 12));
          if (nextPath != null &&
              !_disposed &&
              generation == _preloadGeneration) {
            final nextStart = await _resumePosition(next.id);
            if (!_disposed && generation == _preloadGeneration) {
              await pool.preloadNext(
                nextPath,
                start: nextStart,
                prepare: (spare) async {
                  if (spare is MediaKitPlayerService) {
                    await spare.setDecoderMode(
                      pool.softwarePreload ? 'no' : settings.decoderMode,
                    );
                    await spare.setDriveOptimization(
                      settings.externalDriveOptimization,
                    );
                  }
                },
              );
            }
          }
        } catch (e) {
          // 被释放或替换的预加载不算文件损坏。
          if (generation == _preloadGeneration) _preloadErrors[next.id] = e;
        } finally {
          // 只有最新的预加载结束才清除标记。
          if (identical(_preloadTask, task)) _preloading = false;
        }
      }();
    }
  }
}
