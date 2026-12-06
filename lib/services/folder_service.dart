import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';

import '../core/utils.dart';
import '../core/win_native.dart';
import '../models/enums.dart';
import '../models/settings.dart';

class FileEntry {
  FileEntry(this.path, [int? size, DateTime? modified])
    : _size = size,
      _modified = modified;

  final String path;
  int? _size;
  DateTime? _modified;
  FileStat? _stat;

  /// 目录扫描时刻意不做 stat：几千张图的目录里那是秒级开销，而且它挡在
  /// 「开始解码第一张图」前面。真要用到（状态栏 / 按大小时间排序）再按需补。
  int get size => _size ??= _statSync()?.size ?? 0;
  DateTime get modified => _modified ??=
      _statSync()?.modified ?? DateTime.fromMillisecondsSinceEpoch(0);

  bool get hasStat => _size != null && _modified != null;

  void applyStat(FileStat st) {
    _size = st.size;
    _modified = st.modified;
  }

  FileStat? _statSync() {
    try {
      return _stat ??= File(path).statSync();
    } catch (_) {
      return null;
    }
  }

  String get name => p.basename(path);
  String get ext => p.extension(path).toLowerCase();
}

/// 目录扫描 / 排序 / 监听 / 压缩包（cbz）支持
class FolderService extends ChangeNotifier {
  FolderService(this.settings);

  Settings settings;

  String? directory;
  String? archivePath; // 当前浏览的是压缩包时的原始路径
  List<FileEntry> entries = [];
  int index = -1;
  bool loading = false;
  bool markedOnly = false;
  List<FileEntry>? _unfiltered;
  Set<String>? _markSet;

  /// 文件夹平铺：把 [directory] 及其所有子文件夹里的图片摊成一个列表
  bool flat = false;
  int _loadGen = 0;
  int _sortGen = 0;

  StreamSubscription<WatchEvent>? _watchSub;
  Timer? _watchDebounce;
  Timer? _watchStartTimer;
  int _randomSeed = 1;

  FileEntry? get current =>
      (index >= 0 && index < entries.length) ? entries[index] : null;
  String? get currentPath => current?.path;
  int get count => entries.length;
  bool get isEmpty => entries.isEmpty;

  /// 冷启动快路径：先只放要看的那一张，让解码立即开始；
  /// 完整目录列表由随后的 [open] 在后台补齐。
  void seedSingle(String path) {
    directory = p.dirname(path);
    archivePath = null;
    flat = false;
    _unfiltered = null;
    _markSet = null;
    markedOnly = false;
    entries = [FileEntry(path)];
    index = 0;
    loading = true;
    notifyListeners();
  }

  /// 打开图片 / 目录 / 压缩包
  Future<void> open(String rawPath) async {
    final path = p.normalize(rawPath.replaceAll('"', ''));
    // 打开新的图片 / 目录时退出平铺和标记过滤
    flat = false;
    _unfiltered = null;
    _markSet = null;
    markedOnly = false;
    if (await FileSystemEntity.isDirectory(path)) {
      await _loadDirectory(path, select: null);
      return;
    }
    if (isArchiveFile(path) && settings.openArchives) {
      await _openArchive(path);
      return;
    }
    await _loadDirectory(p.dirname(path), select: path);
  }

  Future<void> _openArchive(String path) async {
    loading = true;
    notifyListeners();
    try {
      final tmp = Directory(
        p.join(
          Directory.systemTemp.path,
          'limeimage_${path.hashCode.toUnsigned(32)}',
        ),
      );
      if (!await tmp.exists()) {
        await tmp.create(recursive: true);
        await extractFileToDisk(path, tmp.path);
      }
      archivePath = path;
      await _loadDirectory(tmp.path, select: null, recursive: true);
    } catch (e) {
      debugPrint('[lime image] 压缩包解析失败: $e');
      loading = false;
      notifyListeners();
    }
  }

  Future<void> _loadDirectory(
    String dir, {
    String? select,
    bool recursive = false,
  }) async {
    final gen = ++_loadGen;
    loading = true;
    directory = dir;
    if (!recursive) archivePath = null;
    notifyListeners();

    final found = await _scanEntries(dir, recursive: recursive);
    // 扫描期间又发起了新的加载（比如快速切换平铺），丢弃旧结果
    if (gen != _loadGen) return;

    entries = found;
    if (_sortNeedsStat && entries.any((e) => !e.hasStat)) {
      await _ensureStats();
    }
    if (gen != _loadGen) return;
    await _applySortAsync();
    if (gen != _loadGen) return;
    // 只看标记项时重新扫描（刷新 / 平铺切换）也要保持过滤
    if (markedOnly && _markSet != null) {
      _unfiltered = entries;
      entries = entries.where((e) => _markSet!.contains(e.path)).toList();
    }
    if (select != null) {
      index = entries.indexWhere((e) => p.equals(e.path, select));
      if (index < 0 && !markedOnly && await File(select).exists()) {
        // 扩展名不在支持列表里，也允许单独打开
        entries.insert(0, FileEntry(select));
        index = 0;
      }
    } else {
      index = entries.isEmpty ? -1 : 0;
    }
    loading = false;
    _startWatching();
    notifyListeners();
  }

  Future<List<FileEntry>> _scanEntries(
    String dir, {
    required bool recursive,
  }) async {
    if (WinNative.isAvailable) {
      final allowed = settings.hideUndecodableFiles
          ? kKnownImageExtensions.intersection(decodableExtensions)
          : kKnownImageExtensions;
      final nativeEntries = await WinNative.scanDirectory(
        dir,
        recursive: recursive,
        includeHidden: settings.includeHidden,
        extensions: allowed,
      );
      if (nativeEntries != null) {
        return [
          for (final e in nativeEntries)
            FileEntry(
              e.path,
              e.size,
              DateTime.fromMillisecondsSinceEpoch(e.modifiedMs),
            ),
        ];
      }
    }

    final found = <FileEntry>[];
    try {
      final d = Directory(dir);
      final stream = d.list(recursive: recursive, followLinks: false);
      await for (final e in stream) {
        if (e is! File) continue;
        final name = p.basename(e.path);
        if (!settings.includeHidden && name.startsWith('.')) continue;
        if (!isImageFile(e.path)) continue;
        // 默认列出所有认得出的图片，保持浏览连续性；
        // 只有用户明确要求“干净列表”时才按运行时解码能力过滤
        if (settings.hideUndecodableFiles && !isDecodableFile(e.path)) {
          continue;
        }
        // 注意：这里不做 stat。大目录下每个文件一次 await stat 是冷启动的大头，
        // 大小/时间由 FileEntry 按需或 _ensureStats() 批量补。
        found.add(FileEntry(e.path));
      }
    } catch (e) {
      debugPrint('[lime image] 目录扫描失败: $e');
    }
    return found;
  }

  Future<void> refresh() async {
    final keep = currentPath;
    if (directory == null) return;
    await _loadDirectory(
      directory!,
      select: keep,
      recursive: archivePath != null || flat,
    );
  }

  /// 进入 / 退出文件夹平铺。
  ///
  /// 进入：以当前文件夹为根，递归列出所有子文件夹的图片，保持当前图不变。
  /// 退出：回到进入平铺时的那个文件夹。正在看的图如果就在这个文件夹里，就停在它上面；
  /// 如果在子文件夹里，就从这个文件夹的第一张开始。
  /// 返回 false 表示无法切换（压缩包本身已是递归列表）。
  Future<bool> setFlat(bool on) async {
    if (on == flat) return true;
    if (archivePath != null || directory == null) return false;
    final keep = currentPath;
    final root = directory!;
    flat = on;
    if (on) {
      await _loadDirectory(root, select: keep, recursive: true);
    } else {
      final inRoot = keep != null && p.equals(p.dirname(keep), root);
      await _loadDirectory(root, select: inRoot ? keep : null);
    }
    return true;
  }

  /// 平铺时显示用：当前图相对平铺根目录的子文件夹（根目录下为空串）
  String relativeDir(String path) {
    final root = directory;
    if (root == null) return p.dirname(path);
    final rel = p.relative(p.dirname(path), from: root);
    return rel == '.' ? '' : rel;
  }

  void _startWatching() {
    _watchSub?.cancel();
    _watchSub = null;
    _watchStartTimer?.cancel();
    if (!settings.watchFolder || directory == null || archivePath != null) {
      return;
    }
    // DirectoryWatcher 启动时会自己先列一遍目录，冷启动时别跟首屏抢 IO
    _watchStartTimer = Timer(const Duration(seconds: 2), _beginWatch);
  }

  void _beginWatch() {
    if (!settings.watchFolder || directory == null || archivePath != null) {
      return;
    }
    try {
      final w = DirectoryWatcher(
        directory!,
        pollingDelay: const Duration(seconds: 2),
      );
      _watchSub = w.events.listen((_) {
        _watchDebounce?.cancel();
        _watchDebounce = Timer(const Duration(milliseconds: 500), refresh);
      }, onError: (_) {});
    } catch (_) {}
  }

  bool get _sortNeedsStat =>
      settings.sortField == SortField.time ||
      settings.sortField == SortField.size;

  /// 批量补 stat（只在排序真的需要时跑）。分批并发，别一个一个 await。
  Future<void> _ensureStats() async {
    final pending = entries.where((e) => !e.hasStat).toList();
    if (pending.isEmpty) return;
    const batch = 64;
    for (var i = 0; i < pending.length; i += batch) {
      final slice = pending.skip(i).take(batch);
      await Future.wait(
        slice.map((e) async => e.applyStat(await File(e.path).stat())),
      );
    }
  }

  // —— 排序 ——
  void sortBy(SortField field, bool ascending) {
    settings.sortField = field;
    settings.sortAscending = ascending;
    if (field == SortField.random) {
      _randomSeed = DateTime.now().millisecondsSinceEpoch;
    }
    _resortKeepingCurrent();
  }

  void _resortKeepingCurrent() {
    final sortGen = ++_sortGen;
    final loadGen = _loadGen;
    final needsAsyncStat = _sortNeedsStat && entries.any((e) => !e.hasStat);
    final needsAsyncNativeSort =
        settings.sortField == SortField.name &&
        settings.naturalSort &&
        WinNative.isAvailable &&
        entries.length > 256;
    if (!needsAsyncStat && !needsAsyncNativeSort) {
      final keep = currentPath;
      _applySortSync();
      if (keep != null) index = entries.indexWhere((e) => e.path == keep);
      if (index < 0) index = entries.isEmpty ? -1 : 0;
      notifyListeners();
      return;
    }
    unawaited(_resortKeepingCurrentAsync(sortGen, loadGen));
  }

  Future<void> _resortKeepingCurrentAsync(int sortGen, int loadGen) async {
    // 按时间/大小排时先把 stat 补齐（异步），否则比较器里会触发成千上万次同步 stat
    if (_sortNeedsStat && entries.any((e) => !e.hasStat)) {
      await _ensureStats();
      if (sortGen != _sortGen || loadGen != _loadGen) return;
    }
    final keep = currentPath;
    await _applySortAsync();
    if (sortGen != _sortGen || loadGen != _loadGen) return;
    if (keep != null) index = entries.indexWhere((e) => e.path == keep);
    if (index < 0) index = entries.isEmpty ? -1 : 0;
    notifyListeners();
  }

  int _compareNames(String a, String b) {
    if (!settings.naturalSort) {
      return a.toLowerCase().compareTo(b.toLowerCase());
    }
    if (WinNative.isAvailable) {
      final cmp = WinNative.naturalCompareSync(a, b);
      if (cmp != null) return cmp;
    }
    return naturalCompare(a, b);
  }

  Future<void> _applySortAsync() async {
    if (settings.sortField == SortField.name &&
        settings.naturalSort &&
        WinNative.isAvailable &&
        entries.length > 256) {
      final asc = settings.sortAscending;
      if (flat) {
        await _sortFlatNaturalAsync(asc);
      } else {
        final names = entries.map((e) => e.name).toList();
        final order = await WinNative.sortNaturalIndices(names, ascending: asc);
        if (order != null && order.length == entries.length) {
          entries = order.map((i) => entries[i]).toList();
          return;
        }
      }
    }
    _applySortSync();
  }

  Future<void> _sortFlatNaturalAsync(bool ascending) async {
    final groups = <String, List<FileEntry>>{};
    for (final e in entries) {
      groups.putIfAbsent(relativeDir(e.path), () => <FileEntry>[]).add(e);
    }
    final rootGroup = groups.remove('');
    final dirKeys = groups.keys.toList();
    if (dirKeys.length > 1) {
      final order = await WinNative.sortNaturalIndices(
        dirKeys,
        ascending: ascending,
      );
      if (order != null && order.length == dirKeys.length) {
        final sortedKeys = order.map((i) => dirKeys[i]).toList();
        dirKeys
          ..clear()
          ..addAll(sortedKeys);
      } else {
        final sign = ascending ? 1 : -1;
        dirKeys.sort((a, b) => sign * _compareNames(a, b));
      }
    }

    final sorted = <FileEntry>[];
    Future<void> appendGroup(List<FileEntry> list) async {
      if (list.length > 256) {
        final order = await WinNative.sortNaturalIndices(
          list.map((e) => e.name).toList(),
          ascending: ascending,
        );
        if (order != null && order.length == list.length) {
          for (final i in order) {
            sorted.add(list[i]);
          }
          return;
        }
      } else if (list.length > 1) {
        final order = WinNative.sortNaturalIndicesSync(
          list.map((e) => e.name).toList(),
          ascending: ascending,
        );
        if (order != null && order.length == list.length) {
          for (final i in order) {
            sorted.add(list[i]);
          }
          return;
        }
      }
      final sign = ascending ? 1 : -1;
      list.sort((a, b) => sign * _compareNames(a.name, b.name));
      sorted.addAll(list);
    }

    if (ascending && rootGroup != null) {
      await appendGroup(rootGroup);
    }
    for (final k in dirKeys) {
      await appendGroup(groups[k]!);
    }
    if (!ascending && rootGroup != null) {
      await appendGroup(rootGroup);
    }
    entries = sorted;
  }

  void _applySortSync() {
    final asc = settings.sortAscending ? 1 : -1;
    switch (settings.sortField) {
      case SortField.name:
        if (settings.naturalSort &&
            WinNative.isAvailable &&
            !flat &&
            entries.length > 1) {
          final order = WinNative.sortNaturalIndicesSync(
            entries.map((e) => e.name).toList(),
            ascending: settings.sortAscending,
          );
          if (order != null && order.length == entries.length) {
            entries = order.map((i) => entries[i]).toList();
            return;
          }
        }
        if (flat) {
          // 平铺：先按所在子文件夹分组（根目录的图排最前），组内再按文件名
          final dirs = {for (final e in entries) e.path: relativeDir(e.path)};
          entries.sort((a, b) {
            final da = dirs[a.path]!, db = dirs[b.path]!;
            if (da != db) {
              if (da.isEmpty) return -asc;
              if (db.isEmpty) return asc;
              return asc * _compareNames(da, db);
            }
            return asc * _compareNames(a.name, b.name);
          });
        } else {
          entries.sort((a, b) => asc * _compareNames(a.name, b.name));
        }
      case SortField.time:
        entries.sort((a, b) => asc * a.modified.compareTo(b.modified));
      case SortField.size:
        entries.sort((a, b) => asc * a.size.compareTo(b.size));
      case SortField.type:
        entries.sort((a, b) {
          final c = a.ext.compareTo(b.ext);
          return asc * (c != 0 ? c : _compareNames(a.name, b.name));
        });
      case SortField.random:
        final rnd = math.Random(_randomSeed);
        entries.shuffle(rnd);
    }
  }

  /// 只浏览标记过的文件
  void applyMarkFilter(Set<String> marked) {
    _unfiltered ??= entries;
    _markSet = Set.of(marked);
    final keep = currentPath;
    entries = _unfiltered!.where((e) => marked.contains(e.path)).toList();
    markedOnly = true;
    index = keep == null ? 0 : entries.indexWhere((e) => e.path == keep);
    if (index < 0) index = entries.isEmpty ? -1 : 0;
    notifyListeners();
  }

  void clearMarkFilter() {
    if (_unfiltered == null) return;
    final keep = currentPath;
    entries = _unfiltered!;
    _unfiltered = null;
    _markSet = null;
    markedOnly = false;
    if (keep != null) index = entries.indexWhere((e) => e.path == keep);
    if (index < 0) index = entries.isEmpty ? -1 : 0;
    notifyListeners();
  }

  // —— 导航 ——
  bool goTo(int newIndex) {
    if (entries.isEmpty) return false;
    var i = newIndex;
    if (i < 0 || i >= entries.length) {
      if (!settings.wrapAround) {
        i = i.clamp(0, entries.length - 1);
      } else {
        i = ((i % entries.length) + entries.length) % entries.length;
      }
    }
    if (i == index) return false;
    index = i;
    notifyListeners();
    return true;
  }

  bool step(int delta) => goTo(index + delta);

  bool goToPath(String path) {
    final i = entries.indexWhere((e) => p.equals(e.path, path));
    if (i < 0) return false;
    return goTo(i);
  }

  bool get canGoNext =>
      settings.wrapAround ? entries.length > 1 : index < entries.length - 1;
  bool get canGoPrev => settings.wrapAround ? entries.length > 1 : index > 0;

  /// 相邻若干张（用于预取，按翻页方向优先排列）
  List<String> neighbors(int radius, {int direction = 1}) {
    if (entries.isEmpty || radius <= 0) return const [];
    final step = direction < 0 ? -1 : 1;
    final out = <String>[];
    final seen = <int>{index};

    void tryAdd(int rawIndex) {
      var j = rawIndex;
      if (settings.wrapAround) {
        j = ((rawIndex % entries.length) + entries.length) % entries.length;
      }
      if (j >= 0 && j < entries.length && seen.add(j)) {
        out.add(entries[j].path);
      }
    }

    for (var d = 1; d <= radius; d++) {
      tryAdd(index + step * d);
    }
    for (var d = 1; d <= radius; d++) {
      tryAdd(index - step * d);
    }
    return out;
  }

  void removeCurrent() {
    if (index < 0 || index >= entries.length) return;
    entries.removeAt(index);
    if (entries.isEmpty) {
      index = -1;
    } else if (index >= entries.length) {
      index = entries.length - 1;
    }
    notifyListeners();
  }

  void replaceCurrentPath(String newPath) {
    if (current == null) return;
    final old = entries[index];
    entries[index] = FileEntry(
      newPath,
      old.hasStat ? old.size : null,
      old.hasStat ? old.modified : null,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _watchSub?.cancel();
    _watchDebounce?.cancel();
    _watchStartTimer?.cancel();
    super.dispose();
  }
}
