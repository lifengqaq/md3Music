import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../core/services/song_download_storage.dart';
import '../data/models/download_record.dart';
import '../data/models/song.dart';
import '../services/kugou_api/kugou_api_client.dart';
import '../services/kugou_api/kugou_models.dart';
import '../services/kugou_server.dart';
import 'player_provider.dart' show AudioQuality;

/// 播放取流解析结果（内部使用，屏蔽云盘与常规在线接口差异）。
class ResolvedDownloadStream {
  const ResolvedDownloadStream({
    required this.url,
    required this.actualQuality,
    this.fileSize = 0,
    this.extName,
    this.isTrial = false,
  });

  final String url;
  final String actualQuality;
  final int fileSize;
  final String? extName;
  final bool isTrial;
}

/// 播放取流解析器函数签名（便于测试注入，默认走 [KugouApiClient] 播放取流链路）。
typedef DownloadStreamResolver =
    Future<ResolvedDownloadStream?> Function(
      Song song,
      AudioQuality requestedQuality,
    );

/// 单任务音频流下载器函数签名（便于测试注入，默认走 Dio 流式下载 + 断点续传）。
typedef DownloadStreamRunner =
    Future<DownloadedFileResult> Function({
      required SongDownloadItem task,
      required ResolvedDownloadStream stream,
      required File partFile,
      required CancelToken cancelToken,
      required void Function(int received, int total, double speedBytesPerSec)
      onProgress,
    });

/// 音频流落盘校验结果。
class DownloadedFileResult {
  const DownloadedFileResult({
    required this.filePath,
    required this.fileName,
    required this.format,
    required this.sizeBytes,
  });

  final String filePath;
  final String fileName;
  final String format;
  final int sizeBytes;
}

class _DownloadAbortException implements Exception {
  const _DownloadAbortException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 应用级歌曲下载管理 Provider。
///
/// 核心原则：
/// 1. **仅使用播放取流链接**（`/song/url` & `/song/url/new` 均走 `behavior: "play"`，
///    云盘歌曲走 `/user/cloud/url`），从而拿到未加密的 MP3 / FLAC 原始音频直链；
/// 2. **音质独立于当前播放音质**：每次点击下载由用户显式选择音质并传入 [enqueue]，
///    不读取 `PlayerProvider.audioQuality`；
/// 3. **应用级常驻队列**：支持多任务并发（默认 2 路）、断点续传、暂停/继续/重试/取消、
///    文件头未加密格式校验与 JSON 持久化。
class DownloadProvider extends ChangeNotifier {
  DownloadProvider({
    SongDownloadStorage? storage,
    DownloadStreamResolver? streamResolver,
    DownloadStreamRunner? streamRunner,
    Future<Map<String, dynamic>?> Function(String hash, String? albumId)?
    privilegeFetcher,
    int maxConcurrent = 2,
    bool autoInit = true,
  }) : _storage = storage ?? SongDownloadStorage(),
       _streamResolver = streamResolver,
       _streamRunner = streamRunner,
       _privilegeFetcher = privilegeFetcher,
       _maxConcurrent = maxConcurrent.clamp(1, 4) {
    if (autoInit) {
      unawaited(ensureInitialized());
    }
  }

  final SongDownloadStorage _storage;
  final DownloadStreamResolver? _streamResolver;
  final DownloadStreamRunner? _streamRunner;
  final Future<Map<String, dynamic>?> Function(String hash, String? albumId)?
  _privilegeFetcher;
  final int _maxConcurrent;

  final Dio _downloadDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 45),
      followRedirects: true,
      maxRedirects: 5,
    ),
  );

  final List<SongDownloadItem> _tasks = <SongDownloadItem>[];
  final Map<String, CancelToken> _cancelTokens = <String, CancelToken>{};
  final Set<String> _pauseRequested = <String>{};
  final Set<String> _cancelRequested = <String>{};
  final Set<String> _runningIds = <String>{};

  Future<void>? _initFuture;
  bool _initialized = false;
  bool _disposed = false;
  String? _resolvedDownloadPath;
  String? _customDownloadPath;
  Timer? _persistDebounce;

  bool get isInitialized => _initialized;
  String? get downloadDirectoryPath => _resolvedDownloadPath;
  String? get customDownloadDirectory => _customDownloadPath;

  /// 全部任务（按创建时间倒序，最新任务在前）。
  List<SongDownloadItem> get tasks => List.unmodifiable(_tasks);

  /// 已完成任务列表（按完成时间倒序）。
  List<SongDownloadItem> get completedTasks {
    final list = _tasks.where((t) => t.isCompleted).toList();
    list.sort((a, b) {
      final at = a.completedAt ?? a.createdAt;
      final bt = b.completedAt ?? b.createdAt;
      return bt.compareTo(at);
    });
    return list;
  }

  /// 下载队列中的非完成任务（进行中 / 等待 / 暂停 / 失败 / 已取消）。
  List<SongDownloadItem> get queueTasks =>
      _tasks.where((t) => !t.isCompleted).toList(growable: false);

  /// 正在运行或排队中的活跃任务数（用于 UI 入口徽标）。
  int get activeCount => _tasks.where((t) => t.isInFlight).length;

  /// 进行中 + 暂停 + 失败的队列总数。
  int get queueCount => queueTasks.length;

  int get completedCount => _tasks.where((t) => t.isCompleted).length;
  int get pausedCount => _tasks.where((t) => t.isPaused).length;
  int get failedCount => _tasks.where((t) => t.isFailed).length;

  bool get hasActiveDownloads => activeCount > 0;
  bool get hasPausedDownloads => pausedCount > 0;
  bool get hasFailedDownloads => failedCount > 0;

  /// 已下载文件累计占用字节数。
  int get totalCompletedBytes {
    var sum = 0;
    for (final t in _tasks) {
      if (t.isCompleted) sum += t.effectiveSizeBytes;
    }
    return sum;
  }

  /// 查询某首歌所有已完成下载的版本（可能包含多种音质）。
  List<SongDownloadItem> completedTasksForSong(String songId) {
    final target = songId.trim().toLowerCase();
    return _tasks
        .where((t) => t.isCompleted && t.songId.trim().toLowerCase() == target)
        .toList(growable: false);
  }

  /// 查询某首歌当前正在下载/排队中的任务（无则返回 `null`）。
  SongDownloadItem? activeTaskForSong(String songId) {
    final target = songId.trim().toLowerCase();
    for (final t in _tasks) {
      if (t.isInFlight && t.songId.trim().toLowerCase() == target) {
        return t;
      }
    }
    return null;
  }

  /// 查询某首歌在指定音质下的现有任务记录（用于音质选择弹层展示状态标签）。
  SongDownloadItem? taskFor(
    Song song,
    AudioQuality quality,
  ) {
    final id = SongDownloadItem.buildTaskId(
      song.id,
      quality,
      isCloud: song.isCloud,
    );
    for (final t in _tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// 是否已下载该歌曲（任意音质）。
  bool isSongDownloaded(String songId) {
    final target = songId.trim().toLowerCase();
    return _tasks.any(
      (t) => t.isCompleted && t.songId.trim().toLowerCase() == target,
    );
  }

  /// 初始化：读取持久化的任务索引与下载目录。
  Future<void> ensureInitialized() {
    if (_initialized) return Future<void>.value();
    return _initFuture ??= _doInit();
  }

  Future<void> _doInit() async {
    try {
      await refreshStorageInfo(notify: false);
      final loaded = await _storage.loadTasks();
      var dirty = false;
      final restored = <SongDownloadItem>[];
      for (final item in loaded) {
        if (item.isInFlight) {
          // App 上次退出时未完成的任务恢复为已暂停，避免重启后静默耗流量。
          restored.add(
            item.copyWith(
              status: DownloadTaskStatus.paused,
              speedBytesPerSec: 0,
              clearError: true,
            ),
          );
          dirty = true;
        } else if (item.isCompleted) {
          final path = item.filePath;
          final exists =
              path != null && path.isNotEmpty && await File(path).exists();
          if (exists) {
            restored.add(item.copyWith(speedBytesPerSec: 0));
          } else {
            // 文件被外部删除时降级为已取消并提示，用户可一键重新下载或移除记录。
            restored.add(
              item.copyWith(
                status: DownloadTaskStatus.failed,
                error: '本地文件已被移除，可点击重试重新下载',
                speedBytesPerSec: 0,
              ),
            );
            dirty = true;
          }
        } else {
          restored.add(item.copyWith(speedBytesPerSec: 0));
        }
      }
      _tasks
        ..clear()
        ..addAll(restored);
      _initialized = true;
      if (dirty) {
        await _storage.saveTasks(_tasks);
      }
    } catch (e) {
      debugPrint('[DownloadProvider] 初始化失败: $e');
      _initialized = true;
    } finally {
      _notify();
    }
  }

  /// 刷新当前生效的下载目录与自定义目录配置。
  Future<void> refreshStorageInfo({bool notify = true}) async {
    try {
      final dir = await _storage.resolveDownloadDirectory();
      final custom = await _storage.getCustomDownloadDirectory();
      _resolvedDownloadPath = dir.path;
      _customDownloadPath = custom;
    } catch (e) {
      debugPrint('[DownloadProvider] 读取下载目录失败: $e');
    }
    if (notify) _notify();
  }

  /// 更改自定义下载目录；传 `null` 恢复默认目录。返回是否设置成功。
  Future<bool> setCustomDownloadDirectory(String? path) async {
    final ok = await _storage.setCustomDownloadDirectory(path);
    if (ok) {
      await refreshStorageInfo(notify: true);
    }
    return ok;
  }

  /// 探测单首在线歌曲各音质档位的大小与 VIP 权限（来自 `/privilege/lite`）。
  Future<Map<AudioQuality, DownloadQualityOption>> probeSongQualities(
    Song song,
  ) async {
    if (!song.isOnline || song.isCloud || song.id.trim().isEmpty) {
      return const <AudioQuality, DownloadQualityOption>{};
    }
    try {
      final fetcher =
          _privilegeFetcher ??
          (hash, albumId) =>
              KugouApiClient().getPrivilegeLite(hash, albumId: albumId);
      final resp = await fetcher(song.id, song.albumId);
      if (resp == null) return const <AudioQuality, DownloadQualityOption>{};
      return parsePrivilegeQualities(resp, song.id);
    } catch (e) {
      debugPrint('[DownloadProvider] 探测音质信息失败: $e');
      return const <AudioQuality, DownloadQualityOption>{};
    }
  }

  /// 解析 `/privilege/lite` 响应为各 [AudioQuality] 的大小与权限映射。
  static Map<AudioQuality, DownloadQualityOption> parsePrivilegeQualities(
    Map<String, dynamic> resp,
    String hash,
  ) {
    final result = <AudioQuality, DownloadQualityOption>{};
    final dataList = resp['data'];
    Map<String, dynamic>? record;
    if (dataList is List && dataList.isNotEmpty && dataList.first is Map) {
      record = Map<String, dynamic>.from(dataList.first as Map);
    }
    final audioInfo = record?['audio_info'] is Map
        ? Map<String, dynamic>.from(record!['audio_info'] as Map)
        : null;

    int? parseInt(Object? v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v.trim());
      return null;
    }

    bool parseFlag(Object? v) => v == true || v == 1 || v == '1';

    // 1. 优先读取响应顶层 `quality_vip`（含 exists / obtainable / need_vip / size_text）。
    final qualityVip = resp['quality_vip'];
    if (qualityVip is List) {
      final normalizedHash = hash.trim().toLowerCase();
      List<dynamic>? matchedQualities;
      for (final item in qualityVip) {
        if (item is! Map) continue;
        final entryHash = item['hash']?.toString().trim().toLowerCase();
        if (entryHash == normalizedHash || qualityVip.length == 1) {
          final qList = item['qualities'];
          if (qList is List) {
            matchedQualities = qList;
            if (entryHash == normalizedHash) break;
          }
        }
      }
      if (matchedQualities != null) {
        for (final raw in matchedQualities) {
          if (raw is! Map) continue;
          final map = Map<String, dynamic>.from(raw);
          final quality = tryParseDownloadQuality(map['quality']?.toString());
          if (quality == null) continue;
          final exists = map.containsKey('exists')
              ? parseFlag(map['exists'])
              : null;
          final obtainable = map.containsKey('obtainable')
              ? (parseFlag(map['obtainable']) || parseFlag(map['free_listen']))
              : null;
          final needVip = parseFlag(map['need_vip']);
          final requireVipType = map['require_vip_type']?.toString().trim();
          final sizeBytes = parseInt(
            map['filesize'] ?? map['file_size'] ?? map['size'],
          );
          var sizeText = map['size_text']?.toString().trim();
          if ((sizeText == null || sizeText.isEmpty) &&
              sizeBytes != null &&
              sizeBytes > 0) {
            sizeText = SongDownloadStorage.formatBytes(sizeBytes);
          }
          result[quality] = DownloadQualityOption(
            quality: quality,
            exists: exists,
            obtainable: obtainable,
            needVip: needVip,
            requireVipType:
                (requireVipType != null && requireVipType.isNotEmpty)
                ? requireVipType
                : null,
            sizeText: (sizeText != null && sizeText.isNotEmpty)
                ? sizeText
                : null,
            sizeBytes: sizeBytes,
          );
        }
      }
    }

    // 2. 用 `audio_info.filesize_*` 补齐缺失的文件大小。
    if (audioInfo != null) {
      const sizeKeys = <(AudioQuality, List<String>)>[
        (AudioQuality.standard, ['filesize_128', 'filesize']),
        (AudioQuality.high, ['filesize_320']),
        (AudioQuality.flac, ['filesize_flac']),
        (AudioQuality.hires, ['filesize_high']),
        (AudioQuality.viper, ['filesize_viper_tape']),
      ];
      for (final (q, keys) in sizeKeys) {
        final existing = result[q];
        if (existing != null &&
            existing.sizeText != null &&
            existing.sizeText!.isNotEmpty) {
          continue;
        }
        int? bytes;
        for (final key in keys) {
          final parsed = parseInt(audioInfo[key]);
          if (parsed != null && parsed > 0) {
            bytes = parsed;
            break;
          }
        }
        if (bytes != null) {
          result[q] = DownloadQualityOption(
            quality: q,
            exists: existing?.exists ?? true,
            obtainable: existing?.obtainable,
            needVip: existing?.needVip ?? false,
            requireVipType: existing?.requireVipType,
            sizeText: SongDownloadStorage.formatBytes(bytes),
            sizeBytes: bytes,
          );
        }
      }
    }

    return result;
  }

  /// 将单首歌曲按用户显式选定的 [quality] 加入下载队列。
  Future<DownloadEnqueueResult> enqueue(
    Song song, {
    required AudioQuality quality,
  }) async {
    await ensureInitialized();
    if (!song.isOnline || song.id.trim().isEmpty) {
      return const DownloadEnqueueResult(
        state: DownloadEnqueueState.unsupported,
        message: '本地歌曲无需下载',
      );
    }

    final taskId = SongDownloadItem.buildTaskId(
      song.id,
      quality,
      isCloud: song.isCloud,
    );
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx >= 0) {
      final existing = _tasks[idx];
      if (existing.isCompleted) {
        final path = existing.filePath;
        if (path != null && path.isNotEmpty && await File(path).exists()) {
          return DownloadEnqueueResult(
            state: DownloadEnqueueState.alreadyCompleted,
            message: '「${song.displayName}」该音质已下载',
            item: existing,
          );
        }
      } else if (existing.isInFlight) {
        return DownloadEnqueueResult(
          state: DownloadEnqueueState.alreadyActive,
          message: '「${song.displayName}」已在下载队列中',
          item: existing,
        );
      }

      // 暂停 / 失败 / 已取消 / 文件缺失 → 重新激活并置顶队列。
      final restarted = existing.copyWith(
        song: song,
        requestedQuality: quality,
        status: DownloadTaskStatus.queued,
        speedBytesPerSec: 0,
        clearError: true,
        clearCompletedAt: true,
        receivedBytes: existing.isPaused ? existing.receivedBytes : 0,
        totalBytes: existing.isPaused ? existing.totalBytes : 0,
        clearFilePath: !existing.isPaused,
        clearFileName: !existing.isPaused,
      );
      _tasks
        ..removeAt(idx)
        ..insert(0, restarted);
      _schedulePersist(immediate: true);
      _notify();
      _pumpQueue();
      return DownloadEnqueueResult(
        state: DownloadEnqueueState.restarted,
        message: song.isCloud
            ? '已重新加入下载队列（云盘原文件）'
            : '已重新加入下载队列（${quality.label}）',
        item: restarted,
      );
    }

    final item = SongDownloadItem(
      id: taskId,
      song: song,
      requestedQuality: quality,
      status: DownloadTaskStatus.queued,
      createdAt: DateTime.now(),
    );
    _tasks.insert(0, item);
    _schedulePersist(immediate: true);
    _notify();
    _pumpQueue();
    return DownloadEnqueueResult(
      state: DownloadEnqueueState.enqueued,
      message: song.isCloud
          ? '已加入下载队列（云盘原文件）'
          : '已加入下载队列（${quality.label}）',
      item: item,
    );
  }

  /// 批量将多首歌曲按用户显式选定的 [quality] 加入下载队列。
  Future<DownloadBatchResult> enqueueBatch(
    Iterable<Song> songs, {
    required AudioQuality quality,
  }) async {
    await ensureInitialized();
    var started = 0;
    var alreadyCompleted = 0;
    var alreadyActive = 0;
    var unsupported = 0;
    final seenIds = <String>{};

    for (final song in songs) {
      if (!song.isOnline || song.id.trim().isEmpty) {
        unsupported++;
        continue;
      }
      final key = '${song.id.trim().toLowerCase()}|${song.isCloud}';
      if (!seenIds.add(key)) continue;
      final res = await enqueue(song, quality: quality);
      switch (res.state) {
        case DownloadEnqueueState.enqueued:
        case DownloadEnqueueState.restarted:
          started++;
        case DownloadEnqueueState.alreadyCompleted:
          alreadyCompleted++;
        case DownloadEnqueueState.alreadyActive:
          alreadyActive++;
        case DownloadEnqueueState.unsupported:
          unsupported++;
      }
    }

    return DownloadBatchResult(
      startedCount: started,
      alreadyCompletedCount: alreadyCompleted,
      alreadyActiveCount: alreadyActive,
      unsupportedCount: unsupported,
    );
  }

  /// 暂停单条下载任务（保留 `.part` 分片供续传）。
  void pauseTask(String taskId) {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.canPause) return;

    if (_runningIds.contains(taskId)) {
      _pauseRequested.add(taskId);
      _cancelTokens[taskId]?.cancel('paused_by_user');
    }
    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.paused,
      speedBytesPerSec: 0,
      clearError: true,
    );
    _schedulePersist(immediate: true);
    _notify();
  }

  /// 恢复已暂停的任务。
  void resumeTask(String taskId) {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.canResume) return;

    _pauseRequested.remove(taskId);
    _cancelRequested.remove(taskId);
    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.queued,
      speedBytesPerSec: 0,
      clearError: true,
    );
    _schedulePersist(immediate: true);
    _notify();
    _pumpQueue();
  }

  /// 重试失败或已取消的任务。
  Future<void> retryTask(String taskId) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.canRetry) return;

    _pauseRequested.remove(taskId);
    _cancelRequested.remove(taskId);
    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.queued,
      speedBytesPerSec: 0,
      clearError: true,
    );
    _schedulePersist(immediate: true);
    _notify();
    _pumpQueue();
  }

  /// 取消任务并清理未完成的 `.part` 分片文件。
  Future<void> cancelTask(String taskId) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.canCancel) return;

    _pauseRequested.remove(taskId);
    if (_runningIds.contains(taskId)) {
      _cancelRequested.add(taskId);
      _cancelTokens[taskId]?.cancel('cancelled_by_user');
    }
    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.cancelled,
      receivedBytes: 0,
      totalBytes: 0,
      speedBytesPerSec: 0,
      clearError: true,
    );
    final partFile = await _storage.partFileForTask(taskId);
    await _storage.deleteFileIfExists(partFile.path);
    _schedulePersist(immediate: true);
    _notify();
  }

  /// 删除任务记录；[deleteFile] 为 true 时同时删除已落盘音频或残留分片。
  Future<void> removeTask(String taskId, {bool deleteFile = false}) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];

    _pauseRequested.remove(taskId);
    if (_runningIds.contains(taskId)) {
      _cancelRequested.add(taskId);
      _cancelTokens[taskId]?.cancel('removed_by_user');
    }
    _tasks.removeAt(idx);
    if (deleteFile) {
      await _storage.deleteFileIfExists(task.filePath);
    }
    if (!task.isCompleted) {
      final partFile = await _storage.partFileForTask(taskId);
      await _storage.deleteFileIfExists(partFile.path);
    }
    _schedulePersist(immediate: true);
    _notify();
  }

  /// 暂停全部正在运行/排队的任务。
  void pauseAll() {
    var changed = false;
    for (var i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (!task.canPause) continue;
      if (_runningIds.contains(task.id)) {
        _pauseRequested.add(task.id);
        _cancelTokens[task.id]?.cancel('paused_all');
      }
      _tasks[i] = task.copyWith(
        status: DownloadTaskStatus.paused,
        speedBytesPerSec: 0,
        clearError: true,
      );
      changed = true;
    }
    if (changed) {
      _schedulePersist(immediate: true);
      _notify();
    }
  }

  /// 恢复全部已暂停任务。
  void resumeAll() {
    var changed = false;
    for (var i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (!task.canResume) continue;
      _pauseRequested.remove(task.id);
      _cancelRequested.remove(task.id);
      _tasks[i] = task.copyWith(
        status: DownloadTaskStatus.queued,
        speedBytesPerSec: 0,
        clearError: true,
      );
      changed = true;
    }
    if (changed) {
      _schedulePersist(immediate: true);
      _notify();
      _pumpQueue();
    }
  }

  /// 重试全部失败/已取消的任务。
  int retryAllFailed() {
    var count = 0;
    for (var i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (!task.canRetry) continue;
      _pauseRequested.remove(task.id);
      _cancelRequested.remove(task.id);
      _tasks[i] = task.copyWith(
        status: DownloadTaskStatus.queued,
        speedBytesPerSec: 0,
        clearError: true,
      );
      count++;
    }
    if (count > 0) {
      _schedulePersist(immediate: true);
      _notify();
      _pumpQueue();
    }
    return count;
  }

  /// 清除所有失败与已取消的历史队列项。
  Future<int> clearFailedAndCancelled() async {
    final toRemove = _tasks
        .where((t) => t.isFailed || t.isCancelled)
        .map((t) => t.id)
        .toList();
    if (toRemove.isEmpty) return 0;
    for (final id in toRemove) {
      final partFile = await _storage.partFileForTask(id);
      await _storage.deleteFileIfExists(partFile.path);
    }
    _tasks.removeWhere((t) => t.isFailed || t.isCancelled);
    _schedulePersist(immediate: true);
    _notify();
    return toRemove.length;
  }

  void _pumpQueue() {
    if (_disposed) return;
    while (_runningIds.length < _maxConcurrent) {
      SongDownloadItem? next;
      // 按入队先后（列表底部更早）挑选下一个排队任务，保证 FIFO 顺序。
      for (var i = _tasks.length - 1; i >= 0; i--) {
        final candidate = _tasks[i];
        if (candidate.status == DownloadTaskStatus.queued &&
            !_runningIds.contains(candidate.id)) {
          next = candidate;
          break;
        }
      }
      if (next == null) break;
      _runningIds.add(next.id);
      unawaited(_executeTask(next.id));
    }
  }

  Future<void> _executeTask(String taskId) async {
    final cancelToken = CancelToken();
    _cancelTokens[taskId] = cancelToken;

    try {
      final initial = _findTask(taskId);
      if (initial == null || initial.status != DownloadTaskStatus.queued) {
        return;
      }

      _updateTask(
        taskId,
        (t) => t.copyWith(
          status: DownloadTaskStatus.resolving,
          speedBytesPerSec: 0,
          clearError: true,
        ),
      );

      final resolved = await _resolvePlaybackStream(
        initial.song,
        initial.requestedQuality,
      );
      if (_isStopped(taskId, cancelToken)) return;

      if (resolved == null || resolved.url.trim().isEmpty) {
        _failTask(taskId, '无法获取播放取流链接，请检查登录状态或网络后重试');
        return;
      }
      if (resolved.isTrial) {
        _failTask(taskId, '该歌曲需要 VIP/付费，仅获取到试听片段，无法下载完整音频');
        return;
      }

      final updatedBeforeDownload = _updateTask(
        taskId,
        (t) => t.copyWith(
          status: DownloadTaskStatus.downloading,
          actualQuality: resolved.actualQuality,
          totalBytes: resolved.fileSize > 0 ? resolved.fileSize : t.totalBytes,
          clearError: true,
        ),
      );
      if (updatedBeforeDownload == null || _isStopped(taskId, cancelToken)) {
        return;
      }

      final partFile = await _storage.partFileForTask(taskId);
      if (_isStopped(taskId, cancelToken)) return;

      final runner = _streamRunner ?? _downloadWithDio;
      final saved = await runner(
        task: updatedBeforeDownload,
        stream: resolved,
        partFile: partFile,
        cancelToken: cancelToken,
        onProgress: (received, total, speed) {
          if (_isStopped(taskId, cancelToken)) return;
          _updateTask(
            taskId,
            (t) => t.copyWith(
              receivedBytes: received,
              totalBytes: total > 0 ? total : t.totalBytes,
              speedBytesPerSec: speed,
            ),
            persist: false,
          );
        },
      );

      if (_isStopped(taskId, cancelToken)) {
        if (_cancelRequested.contains(taskId)) {
          await _storage.deleteFileIfExists(saved.filePath);
        }
        return;
      }

      _updateTask(
        taskId,
        (t) => t.copyWith(
          status: DownloadTaskStatus.completed,
          receivedBytes: saved.sizeBytes,
          totalBytes: saved.sizeBytes,
          speedBytesPerSec: 0,
          filePath: saved.filePath,
          fileName: saved.fileName,
          format: saved.format,
          clearError: true,
          completedAt: DateTime.now(),
        ),
        immediatePersist: true,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel || _isStopped(taskId, cancelToken)) {
        return;
      }
      _failTask(taskId, _friendlyDioError(e));
    } on _DownloadAbortException catch (e) {
      if (_isStopped(taskId, cancelToken)) return;
      _failTask(taskId, e.message);
    } catch (e) {
      if (_isStopped(taskId, cancelToken)) return;
      debugPrint('[DownloadProvider] 下载任务失败($taskId): $e');
      _failTask(taskId, '下载失败：$e');
    } finally {
      _cancelTokens.remove(taskId);
      _runningIds.remove(taskId);
      _pauseRequested.remove(taskId);
      _cancelRequested.remove(taskId);
      _pumpQueue();
    }
  }

  /// 调用播放取流接口获取未加密 MP3/FLAC 直链。
  Future<ResolvedDownloadStream?> _resolvePlaybackStream(
    Song song,
    AudioQuality requestedQuality,
  ) async {
    final customResolver = _streamResolver;
    if (customResolver != null) {
      return customResolver(song, requestedQuality);
    }

    if (!kIsWeb && KugouApiClient.localServerState.name != 'ready') {
      try {
        await KugouApiServer.start();
      } catch (e) {
        debugPrint('[DownloadProvider] 启动本地 API 服务失败: $e');
      }
    }

    final apiClient = KugouApiClient();
    await apiClient.isLoggedInWhenReady();

    // 云盘歌曲：优先走 /user/cloud/url 播放直链，失败再回退通用播放取流接口。
    if (song.isCloud) {
      try {
        final cloudResp = await apiClient.getUserCloudUrl(
          song.id,
          albumId: song.albumId,
          name: song.title,
          albumAudioId: song.albumAudioId,
        );
        final data = cloudResp?['data'];
        if (data is Map) {
          final map = Map<String, dynamic>.from(data);
          final rawUrl = map['url'];
          String? url;
          if (rawUrl is String && rawUrl.isNotEmpty) {
            url = rawUrl;
          } else if (rawUrl is List && rawUrl.isNotEmpty) {
            url = rawUrl.first.toString();
          }
          if (url != null && url.isNotEmpty) {
            final size = (map['fileSize'] ?? map['file_size'] ?? map['size']);
            final fileSize = size is num
                ? size.toInt()
                : int.tryParse(size?.toString() ?? '') ?? 0;
            final ext = (map['extName'] ?? map['extname'])?.toString().trim();
            return ResolvedDownloadStream(
              url: url,
              actualQuality: song.quality ?? requestedQuality.value,
              fileSize: fileSize,
              extName: (ext != null && ext.isNotEmpty) ? ext : null,
              isTrial: false,
            );
          }
        }
      } catch (e) {
        debugPrint('[DownloadProvider] 获取云盘播放直链失败，尝试回退: $e');
      }
    }

    // 常规在线歌曲：按用户本次选定的 requestedQuality 请求播放取流（绝不复用当前播放音质）。
    final KugouPlayUrl? playUrl = await apiClient.getSongUrlWithFallback(
      song.id,
      quality: requestedQuality.value,
      albumId: song.albumId,
      albumAudioId: song.albumAudioId,
    );
    if (playUrl == null || playUrl.url.isEmpty) {
      return null;
    }
    return ResolvedDownloadStream(
      url: playUrl.url,
      actualQuality: playUrl.quality,
      fileSize: playUrl.fileSize,
      extName: playUrl.extName,
      isTrial: playUrl.isTrial,
    );
  }

  /// 默认流式下载实现：支持 HTTP Range 断点续传、首包未加密格式校验与原子落盘。
  Future<DownloadedFileResult> _downloadWithDio({
    required SongDownloadItem task,
    required ResolvedDownloadStream stream,
    required File partFile,
    required CancelToken cancelToken,
    required void Function(int received, int total, double speedBytesPerSec)
    onProgress,
  }) async {
    if (!await partFile.parent.exists()) {
      await partFile.parent.create(recursive: true);
    }

    var existingBytes = 0;
    if (await partFile.exists()) {
      existingBytes = await partFile.length();
    }

    Future<Response<ResponseBody>> openRequest(int startOffset) {
      final headers = <String, dynamic>{};
      if (startOffset > 0) {
        headers['Range'] = 'bytes=$startOffset-';
      }
      return _downloadDio.get<ResponseBody>(
        stream.url,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          validateStatus: (status) =>
              status != null &&
              ((status >= 200 && status < 300) || status == 416),
        ),
      );
    }

    var response = await openRequest(existingBytes);
    if (response.statusCode == 416 && existingBytes > 0) {
      // 分片偏移超出服务端范围，清理旧分片从头下载。
      await _storage.deleteFileIfExists(partFile.path);
      existingBytes = 0;
      response = await openRequest(0);
    }

    final statusCode = response.statusCode ?? 0;
    if (statusCode < 200 || statusCode >= 300) {
      throw _DownloadAbortException('音频下载失败（HTTP $statusCode）');
    }

    final body = response.data;
    if (body == null) {
      throw const _DownloadAbortException('音频流响应为空');
    }

    final isPartial = statusCode == 206 && existingBytes > 0;
    var received = isPartial ? existingBytes : 0;
    final contentLength =
        int.tryParse(response.headers.value(Headers.contentLengthHeader) ?? '') ??
        0;
    final totalFromRange = _parseContentRangeTotal(
      response.headers.value('content-range'),
    );
    var total = totalFromRange > 0
        ? totalFromRange
        : (isPartial && contentLength > 0
              ? existingBytes + contentLength
              : (contentLength > 0 ? contentLength : stream.fileSize));

    // 若为断点续传，先读取已有分片前 16 字节以获知容器魔数。
    String? detectedFormat;
    final headerSample = <int>[];
    var headerInspected = false;
    if (isPartial) {
      final existingHead = await _readHeadBytes(partFile, 16);
      final inspection = SongDownloadStorage.inspectAudioHeader(existingHead);
      if (!inspection.isValid) {
        await _storage.deleteFileIfExists(partFile.path);
        throw _DownloadAbortException(
          inspection.rejectionReason ?? '音频文件校验失败',
        );
      }
      detectedFormat = inspection.detectedFormat;
      headerInspected = true;
    }

    final sink = partFile.openWrite(
      mode: isPartial ? FileMode.append : FileMode.write,
    );
    var lastReportTime = DateTime.now();
    var bytesSinceLastReport = 0;
    var lastSpeed = 0.0;

    try {
      await for (final chunk in body.stream) {
        if (cancelToken.isCancelled) {
          throw DioException(
            requestOptions: response.requestOptions,
            type: DioExceptionType.cancel,
          );
        }
        if (chunk.isEmpty) continue;

        if (!headerInspected) {
          final need = 16 - headerSample.length;
          if (need > 0) {
            headerSample.addAll(
              chunk.length <= need ? chunk : chunk.sublist(0, need),
            );
          }
          if (headerSample.length >= 12 ||
              (total > 0 && received + chunk.length >= total)) {
            final inspection = SongDownloadStorage.inspectAudioHeader(
              headerSample,
            );
            if (!inspection.isValid) {
              throw _DownloadAbortException(
                inspection.rejectionReason ?? '音频文件格式异常',
              );
            }
            detectedFormat = inspection.detectedFormat;
            headerInspected = true;
          }
        }

        sink.add(chunk);
        received += chunk.length;
        bytesSinceLastReport += chunk.length;

        final now = DateTime.now();
        final elapsedMs = now.difference(lastReportTime).inMilliseconds;
        if (elapsedMs >= 250) {
          lastSpeed = bytesSinceLastReport * 1000.0 / elapsedMs;
          lastReportTime = now;
          bytesSinceLastReport = 0;
          onProgress(received, total, lastSpeed);
        }
      }

      if (!headerInspected && headerSample.isNotEmpty) {
        final inspection = SongDownloadStorage.inspectAudioHeader(headerSample);
        if (!inspection.isValid) {
          throw _DownloadAbortException(
            inspection.rejectionReason ?? '音频文件格式异常',
          );
        }
        detectedFormat = inspection.detectedFormat;
      }

      await sink.flush();
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      // 若校验明确拒绝（加密文件/HTML错误页），清理分片避免下次续传污染。
      if (e is _DownloadAbortException) {
        await _storage.deleteFileIfExists(partFile.path);
      }
      rethrow;
    }
    await sink.close();

    final finalLength = await partFile.exists() ? await partFile.length() : 0;
    if (finalLength <= 0) {
      await _storage.deleteFileIfExists(partFile.path);
      throw const _DownloadAbortException('下载到的音频文件为空');
    }
    if (total > 0 && finalLength < total) {
      throw const _DownloadAbortException('下载连接提前中断，请点击重试继续下载');
    }

    final contentType = response.headers.value(Headers.contentTypeHeader);
    final format = SongDownloadStorage.resolveAudioFormat(
      detectedByHeader: detectedFormat,
      serverExtName: stream.extName,
      streamUrl: stream.url,
      contentType: contentType,
      effectiveQuality: stream.actualQuality,
    );

    final targetDir = await _storage.resolveDownloadDirectory();
    final targetFile = await _storage.buildUniqueTargetFile(
      directory: targetDir,
      song: task.song,
      format: format,
      effectiveQuality: stream.actualQuality,
    );

    try {
      await partFile.rename(targetFile.path);
    } on FileSystemException {
      // 跨卷移动失败时降级为复制再删除。
      await partFile.copy(targetFile.path);
      await _storage.deleteFileIfExists(partFile.path);
    }

    final fileName = targetFile.path.split(RegExp(r'[/\\]')).last;
    return DownloadedFileResult(
      filePath: targetFile.path,
      fileName: fileName,
      format: format,
      sizeBytes: finalLength,
    );
  }

  static int _parseContentRangeTotal(String? header) {
    if (header == null || header.isEmpty) return 0;
    final slash = header.lastIndexOf('/');
    if (slash < 0 || slash >= header.length - 1) return 0;
    return int.tryParse(header.substring(slash + 1).trim()) ?? 0;
  }

  static Future<List<int>> _readHeadBytes(File file, int maxBytes) async {
    final raf = await file.open();
    try {
      return await raf.read(maxBytes);
    } finally {
      await raf.close();
    }
  }

  bool _isStopped(String taskId, CancelToken token) {
    if (_disposed ||
        token.isCancelled ||
        _pauseRequested.contains(taskId) ||
        _cancelRequested.contains(taskId)) {
      return true;
    }
    final current = _findTask(taskId);
    return current == null ||
        current.status == DownloadTaskStatus.paused ||
        current.status == DownloadTaskStatus.cancelled;
  }

  SongDownloadItem? _findTask(String taskId) {
    for (final t in _tasks) {
      if (t.id == taskId) return t;
    }
    return null;
  }

  SongDownloadItem? _updateTask(
    String taskId,
    SongDownloadItem Function(SongDownloadItem current) transform, {
    bool persist = true,
    bool immediatePersist = false,
  }) {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return null;
    final updated = transform(_tasks[idx]);
    _tasks[idx] = updated;
    if (persist) {
      _schedulePersist(immediate: immediatePersist);
    }
    _notify();
    return updated;
  }

  void _failTask(String taskId, String message) {
    _updateTask(
      taskId,
      (t) => t.copyWith(
        status: DownloadTaskStatus.failed,
        speedBytesPerSec: 0,
        error: message,
      ),
      immediatePersist: true,
    );
  }

  String _friendlyDioError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return '网络超时，请点击重试';
      case DioExceptionType.connectionError:
        return '网络连接异常，请检查网络后重试';
      case DioExceptionType.badResponse:
        final code = e.response?.statusCode;
        return code != null ? '音频服务器返回异常（HTTP $code）' : '音频服务器响应异常';
      default:
        return '下载出错，请重试';
    }
  }

  void _schedulePersist({bool immediate = false}) {
    if (_disposed) return;
    _persistDebounce?.cancel();
    if (immediate) {
      unawaited(_storage.saveTasks(List<SongDownloadItem>.of(_tasks)));
      return;
    }
    _persistDebounce = Timer(const Duration(milliseconds: 500), () {
      if (_disposed) return;
      unawaited(_storage.saveTasks(List<SongDownloadItem>.of(_tasks)));
    });
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _persistDebounce?.cancel();
    for (final token in _cancelTokens.values) {
      if (!token.isCancelled) token.cancel('provider_disposed');
    }
    _cancelTokens.clear();
    _downloadDio.close(force: true);
    super.dispose();
  }
}
