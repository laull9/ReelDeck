import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reel_deck/database/database.dart' show AppDatabase;
import 'package:reel_deck/database/library_store.dart';
import 'package:reel_deck/feed/feed_controller.dart';
import 'package:reel_deck/player/player_pool.dart';
import 'package:reel_deck/sources/source_manager.dart';
import 'package:reel_deck/sources/source.dart';
import 'package:reel_deck/sources/scanner.dart';
import 'package:reel_deck/sources/source_resolver.dart';
import 'package:path/path.dart' as p;

import '../support/fake_player.dart';

class FailableStore extends LibraryStore {
  FailableStore(super.db);
  bool failScanMetadata = false;

  @override
  Future<void> saveSource(Source source) async {
    if (failScanMetadata) throw StateError('模拟扫描元数据写入失败');
    await super.saveSource(source);
  }
}

class MockScanner implements SourceScanner {
  final List<String> mockPaths;
  bool fail = false;
  MockScanner(this.mockPaths);

  @override
  Future<List<String>> scan(String rootPath, {bool recursive = true}) async {
    if (fail) throw const FileSystemException('模拟目录枚举失败');
    return recursive
        ? mockPaths
        : mockPaths.where((path) => p.dirname(path) == '.').toList();
  }
}

class MockResolver implements SourceResolver {
  bool isAvailable = true;

  @override
  Future<String?> resolveFullPath(Source source, String relativePath) async {
    return p.join(source.lastKnownPath, relativePath);
  }

  @override
  Future<bool> checkAvailability(Source source) async {
    return isAvailable;
  }
}

void main() {
  test('浅扫和扫描失败不丢收藏；重开后仍按递归设置筛选', () async {
    final folder = await Directory.systemTemp.createTemp('source_scan_state');
    addTearDown(() async {
      await folder.delete(recursive: true);
    });
    final dbFile = File(p.join(folder.path, 'library.sqlite'));
    final root = await Directory(p.join(folder.path, 'media')).create();
    await File(p.join(root.path, 'root.mp4')).create();
    final subdir = await Directory(p.join(root.path, 'subdir')).create();
    final nested = await File(p.join(subdir.path, 'nested.mp4')).create();
    final source = Source(
      id: 1,
      name: '测试',
      locator: root.path,
      lastKnownPath: root.path,
      platform: 'test',
    );
    final scanner = MockScanner(['root.mp4', p.join('subdir', 'nested.mp4')]);
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    var store = FailableStore(db);
    var manager = SourceManager(scanner: scanner, store: store);
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });
    await store.saveSource(source);
    await manager.initialize();
    await manager.scanSource(source);
    final id = manager.allMedia.firstWhere((m) => m.fileName == 'nested.mp4').id;
    await db.stateDao.setFavorite(id, true);
    await db.stateDao.updatePosition(id, 12000);
    final revision = manager.revision;
    final lastScan = manager.sources.single.lastScanAt;

    scanner.mockPaths.removeLast(); // 假装完整扫描没有该文件，走删除路径。
    store.failScanMetadata = true;
    await manager.scanSource(source);
    expect(manager.error, contains('模拟扫描元数据写入失败'));
    expect(manager.revision, revision);
    expect(manager.sources.single.lastScanAt, lastScan);
    expect(manager.allMedia.map((m) => m.id), contains(id));
    expect((await store.media()).map((m) => m.id), contains(id));
    expect((await db.stateDao.getState(id))?.favorite, true);

    store.failScanMetadata = false;
    scanner.fail = true;
    await manager.setRecursive(source.id, false);
    expect(manager.error, contains('模拟目录枚举失败'));
    expect(manager.revision, revision + 1);
    expect(manager.sources.single.recursive, false);
    expect(manager.sources.single.lastScanAt, lastScan);

    manager.dispose();
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    store = FailableStore(db);
    manager = SourceManager(scanner: scanner, store: store);
    await manager.initialize();
    expect(manager.sources.single.recursive, false);
    expect(manager.allMedia.map((m) => m.id), contains(id));
    expect((await db.stateDao.getState(id))?.favorite, true);
    expect((await db.stateDao.getState(id))?.lastPosition, 12000);

    final feed = FeedController(
      sourceManager: manager,
      store: store,
      pool: PlayerPool(playerFactory: FakePlayerService.new),
    );
    try {
      await feed.initialize();
      await feed.settled;
      expect(feed.currentFileName, 'root.mp4');
      expect(feed.queueLength, 1);
      scanner.fail = false;
      await manager.scanSource(manager.sources.single);
      await feed.settled;
      expect(feed.queueLength, 1);
      expect((await store.media()).map((m) => m.id), contains(id));

      scanner.mockPaths.add(p.join('subdir', 'nested.mp4'));
      await manager.setRecursive(source.id, true);
      await feed.settled;
      expect(feed.queueLength, 2);
      expect(feed.queue.queue, contains(id));
      expect((await db.stateDao.getState(id))?.lastPosition, 12000);

      await nested.delete();
      scanner.mockPaths.removeLast();
      await manager.scanSource(manager.sources.single);
      await feed.settled;
      expect(feed.queueLength, 1);
      expect((await store.media()).map((m) => m.id), isNot(contains(id)));
      expect(await db.stateDao.getState(id), isNull);
    } finally {
      await feed.close();
      feed.settings.dispose();
    }
  });

  group('SourceManager', () {
    late SourceManager manager;
    late MockScanner scanner;
    late MockResolver resolver;
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('source_manager_test');
      scanner = MockScanner(['video1.mp4', p.join('subdir', 'video2.mkv')]);
      resolver = MockResolver();
      manager = SourceManager(scanner: scanner, resolver: resolver);
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('scanSource updates media list', () async {
      final source = Source(
        id: 1,
        name: 'Test Source',
        locator: tempDir.path,
        lastKnownPath: tempDir.path,
        platform: 'test',
      );

      // Create physical files so size/modified stats work
      await File(p.join(tempDir.path, 'video1.mp4')).create();
      final subDir = await Directory(p.join(tempDir.path, 'subdir')).create();
      await File(p.join(subDir.path, 'video2.mkv')).create();

      // Manager starts empty
      expect(manager.allMedia, isEmpty);

      // Inject the source to manager's internal state
      manager.addSource(source);
      expect(manager.sources.length, 1);

      await manager.scanSource(source);

      expect(manager.allMedia.length, 2);
      final m1 = manager.allMedia.firstWhere((m) => m.fileName == 'video1.mp4');
      expect(m1.extension, 'mp4');
      expect(m1.relativePath, 'video1.mp4');

      final m2 = manager.allMedia.firstWhere((m) => m.fileName == 'video2.mkv');
      expect(m2.extension, 'mkv');
      expect(m2.relativePath, p.join('subdir', 'video2.mkv'));

      // Check lastScanAt is updated
      expect(manager.sources.first.lastScanAt, isNotNull);
    });

    test('removeSource removes source and media', () async {
      final source = Source(
        id: 1,
        name: 'Test Source',
        locator: tempDir.path,
        lastKnownPath: tempDir.path,
        platform: 'test',
      );
      manager.addSource(source);

      await File(p.join(tempDir.path, 'video1.mp4')).create();
      scanner.mockPaths.removeLast();
      await manager.scanSource(source);

      expect(manager.sources, isNotEmpty);
      expect(manager.allMedia, isNotEmpty);

      manager.removeSource(source.id);

      expect(manager.sources, isEmpty);
      expect(manager.allMedia, isEmpty);
    });

    test('toggleSource enables/disables source', () async {
      final source = Source(
        id: 1,
        name: 'Test',
        locator: 'path',
        lastKnownPath: 'path',
        platform: 'test',
        enabled: true,
      );
      manager.addSource(source);

      expect(manager.sources.first.enabled, true);

      manager.toggleSource(1);
      expect(manager.sources.first.enabled, false);

      manager.toggleSource(1);
      expect(manager.sources.first.enabled, true);
    });

    test('启用目录时自动重扫，关闭自动刷新则不扫描', () async {
      await File(p.join(tempDir.path, 'video1.mp4')).create();
      final subDir = await Directory(p.join(tempDir.path, 'subdir')).create();
      await File(p.join(subDir.path, 'video2.mkv')).create();
      final source = Source(
        id: 1,
        name: 'Test',
        locator: tempDir.path,
        lastKnownPath: tempDir.path,
        platform: 'test',
        enabled: false,
      );
      manager.addSource(source);
      await manager.toggleSource(1);
      await manager.toggleSource(1);
      expect(manager.allMedia, isEmpty);

      manager.autoRefresh = true;
      await manager.toggleSource(1);
      expect(manager.sources.first.enabled, true);
      expect(manager.allMedia.length, 2);
      final revision = manager.revision;
      await manager.toggleSource(1);
      expect(manager.sources.first.enabled, false);
      expect(manager.revision, revision + 1);
    });

    test('后台刷新目录未连接时保留索引且不报错', () async {
      await File(p.join(tempDir.path, 'video1.mp4')).create();
      final subDir = await Directory(p.join(tempDir.path, 'subdir')).create();
      await File(p.join(subDir.path, 'video2.mkv')).create();
      final source = Source(
        id: 1,
        name: 'Test',
        locator: tempDir.path,
        lastKnownPath: tempDir.path,
        platform: 'test',
      );
      manager.addSource(source);
      await manager.rescanAll(quiet: true);
      expect(manager.allMedia.length, 2);

      resolver.isAvailable = false;
      await manager.rescanAll(quiet: true);
      expect(manager.error, isNull);
      expect(manager.allMedia.length, 2);
      await manager.rescanAll();
      expect(manager.error, isNotNull);
    });
  });
}
