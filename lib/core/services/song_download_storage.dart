import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/models/download_record.dart';
import '../../data/models/song.dart';
import '../../data/repositories/settings_repository.dart';
import '../../providers/player_provider.dart' show AudioQuality;

/// 音频头部校验结果：用于确认下载流确实是未加密的音频文件并识别真实容器格式。
class AudioHeaderInspection {
  const AudioHeaderInspection._({
    required this.isValid,
    this.detectedFormat,
    this.rejectionReason,
  });

  const AudioHeaderInspection.valid([String? format])
      : this._(isValid: true, detectedFormat: format);

  const AudioHeaderInspection.rejected(String reason)
      : this._(isValid: false, rejectionReason: reason);

  final bool isValid;

  /// 从文件头魔数识别到的真实扩展名（如 `flac` / `mp3` / `m4a` / `ogg` / `wav`）。
  final String? detectedFormat;

  /// 非法/加密文件时的中文提示。
  final String? rejectionReason;
}

/// 歌曲下载存储、命名、音频魔数校验与任务索引持久化服务。
class SongDownloadStorage {
  SongDownloadStorage({
    SettingsRepository? settingsRepository,
    Future<Directory> Function()? indexDirProvider,
    Future<Directory> Function()? downloadDirOverride,
  }) : _settingsRepository = settingsRepository ?? SettingsRepository(),
       _indexDirProvider = indexDirProvider,
       _downloadDirOverride = downloadDirOverride;

  final SettingsRepository _settingsRepository;
  final Future<Directory> Function()? _indexDirProvider;
  final Future<Directory> Function()? _downloadDirOverride;
  Future<void> _saveQueue = Future<void>.value();

  static const String _indexFileName = 'song_downloads_v1.json';
  static const Set<String> supportedAudioExtensions = <String>{
    'flac',
    'mp3',
    'm4a',
    'ogg',
    'wav',
    'aac',
    'opus',
  };

  static const Set<String> _windowsReservedNames = <String>{
    'con',
    'prn',
    'aux',
    'nul',
    'com1',
    'com2',
    'com3',
    'com4',
    'com5',
    'com6',
    'com7',
    'com8',
    'com9',
    'lpt1',
    'lpt2',
    'lpt3',
    'lpt4',
    'lpt5',
    'lpt6',
    'lpt7',
    'lpt8',
    'lpt9',
  };

  /// 解析当前生效的歌曲下载目录，并确保目录已创建且可写。
  Future<Directory> resolveDownloadDirectory() async {
    final override = _downloadDirOverride;
    if (override != null) {
      final dir = await override();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }

    // 1. 优先使用用户在下载管理中自定义的目录。
    final customPath = await _settingsRepository.getDownloadDirectory();
    if (customPath != null &&
        customPath.trim().isNotEmpty &&
        !customPath.startsWith('content://')) {
      final customDir = Directory(customPath.trim());
      if (await _ensureWritableDirectory(customDir)) {
        return customDir;
      }
    }

    // 2. 平台默认目录（按可用性降级，确保 Android 7~16 / Windows / Linux 均可写入）。
    final candidates = await _defaultCandidateDirectories();
    for (final dir in candidates) {
      if (await _ensureWritableDirectory(dir)) {
        return dir;
      }
    }

    // 3. 最终兜底：应用文档目录下的 MD3MusicDownloads。
    final fallbackRoot = await getApplicationDocumentsDirectory();
    final fallback = Directory(
      '${fallbackRoot.path}${Platform.pathSeparator}MD3MusicDownloads',
    );
    if (!await fallback.exists()) {
      await fallback.create(recursive: true);
    }
    return fallback;
  }

  /// 读取用户已设置的自定义下载目录（未设置返回 `null`）。
  Future<String?> getCustomDownloadDirectory() =>
      _settingsRepository.getDownloadDirectory();

  /// 保存或清除自定义下载目录；传入 `null` 或空串恢复默认目录。
  Future<bool> setCustomDownloadDirectory(String? path) async {
    if (path == null || path.trim().isEmpty) {
      await _settingsRepository.setDownloadDirectory(null);
      return true;
    }
    final trimmed = path.trim();
    if (trimmed.startsWith('content://')) {
      return false;
    }
    final dir = Directory(trimmed);
    if (!await _ensureWritableDirectory(dir)) {
      return false;
    }
    await _settingsRepository.setDownloadDirectory(trimmed);
    return true;
  }

  Future<List<Directory>> _defaultCandidateDirectories() async {
    final sep = Platform.pathSeparator;
    final list = <Directory>[];
    if (Platform.isAndroid) {
      // 优先尝试系统公共 Music/MD3Music（在具备写权限或旧版存储环境下可直接被系统/本地音乐发现）。
      list.add(Directory('/storage/emulated/0/Music/MD3Music'));
      // 其次应用外部专属 Music 目录（Android 7~16 均无需额外存储权限，且用户可在文件管理器查看）。
      try {
        final musicDirs = await getExternalStorageDirectories(
          type: StorageDirectory.music,
        );
        if (musicDirs != null && musicDirs.isNotEmpty) {
          list.add(Directory('${musicDirs.first.path}${sep}MD3Music'));
        }
      } catch (_) {}
      try {
        final extDir = await getExternalStorageDirectory();
        if (extDir != null) {
          list.add(Directory('${extDir.path}${sep}Music${sep}MD3Music'));
        }
      } catch (_) {}
    } else if (Platform.isWindows) {
      final home = Platform.environment['USERPROFILE'];
      if (home != null && home.trim().isNotEmpty) {
        list.add(Directory('$home${sep}Music${sep}MD3Music'));
      }
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) {
          list.add(Directory('${downloads.path}${sep}MD3Music'));
        }
      } catch (_) {}
    } else {
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) {
          list.add(Directory('${downloads.path}${sep}MD3Music'));
        }
      } catch (_) {}
    }
    return list;
  }

  Future<bool> _ensureWritableDirectory(Directory dir) async {
    try {
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final probe = File(
        '${dir.path}${Platform.pathSeparator}.md3_write_probe_${DateTime.now().microsecondsSinceEpoch}',
      );
      await probe.writeAsBytes(const <int>[0], flush: false);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 临时分片文件路径（与任务 ID 绑定，暂停/异常中断后支持断点续传）。
  Future<File> partFileForTask(String taskId) async {
    final dir = await resolveDownloadDirectory();
    final safeId = taskId.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
    return File('${dir.path}${Platform.pathSeparator}.$safeId.part');
  }

  /// 清理文件系统不允许的字符并限制长度。
  static String sanitizeFileSegment(String input) {
    var cleaned = input
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    cleaned = cleaned.replaceAll(RegExp(r'^\.+|\.+$'), '').trim();
    if (cleaned.isEmpty) return '';
    if (_windowsReservedNames.contains(cleaned.toLowerCase())) {
      cleaned = '${cleaned}_audio';
    }
    if (cleaned.length > 80) {
      cleaned = cleaned.substring(0, 80).trim();
    }
    return cleaned;
  }

  /// 生成安全且不碰撞的目标文件路径，如 `周杰伦 - 晴天.flac`。
  ///
  /// 同首歌下载多个共享相同扩展名的音质（如 128k 与 320k 均为 `.mp3`）时，
  /// 自动附带音质后缀避免互相覆盖。
  Future<File> buildUniqueTargetFile({
    required Directory directory,
    required Song song,
    required String format,
    required String effectiveQuality,
  }) async {
    final ext = normalizeAudioExtension(format) ?? 'mp3';
    final title = sanitizeFileSegment(song.displayName);
    final artist = isUnknownArtist(song.artist)
        ? ''
        : sanitizeFileSegment(song.artist);
    final baseName = (artist.isNotEmpty && title.isNotEmpty)
        ? '$artist - $title'
        : (title.isNotEmpty
            ? title
            : (artist.isNotEmpty ? artist : 'MD3Music_${song.id}'));

    final sep = Platform.pathSeparator;
    final primary = File('${directory.path}$sep$baseName.$ext');
    if (!await primary.exists()) {
      return primary;
    }

    final qualityTag = sanitizeFileSegment(
      downloadQualityBadgeText(effectiveQuality),
    );
    if (qualityTag.isNotEmpty) {
      final tagged = File('${directory.path}$sep$baseName [$qualityTag].$ext');
      if (!await tagged.exists()) {
        return tagged;
      }
      for (var i = 2; i <= 99; i++) {
        final numbered = File(
          '${directory.path}$sep$baseName [$qualityTag] ($i).$ext',
        );
        if (!await numbered.exists()) {
          return numbered;
        }
      }
    }

    for (var i = 2; i <= 999; i++) {
      final candidate = File('${directory.path}$sep$baseName ($i).$ext');
      if (!await candidate.exists()) {
        return candidate;
      }
    }
    return File(
      '${directory.path}$sep${baseName}_${DateTime.now().millisecondsSinceEpoch}.$ext',
    );
  }

  /// 校验音频流前导字节，确保获取到的是未加密音频而非 KGM/VPR 加密容器或错误网页。
  static AudioHeaderInspection inspectAudioHeader(List<int> bytes) {
    if (bytes.length < 4) {
      return const AudioHeaderInspection.valid();
    }

    // 1. 拦截酷狗加密容器头：KGM / VPR（防误走加密流）。
    if (bytes[0] == 0x7C &&
        bytes[1] == 0xD5 &&
        bytes[2] == 0x32 &&
        bytes[3] == 0xEB) {
      return const AudioHeaderInspection.rejected('获取到加密 KGM 格式，已取消保存');
    }
    if (bytes[0] == 0x05 &&
        bytes[1] == 0x28 &&
        bytes[2] == 0xBC &&
        bytes[3] == 0x96) {
      return const AudioHeaderInspection.rejected('获取到加密 VPR 格式，已取消保存');
    }

    // 2. 拦截 HTML / XML / JSON 文本错误页（CDN 失效或防盗链返回 200 错误页）。
    var firstNonWs = 0;
    while (firstNonWs < bytes.length &&
        firstNonWs < 32 &&
        (bytes[firstNonWs] == 0x20 ||
            bytes[firstNonWs] == 0x09 ||
            bytes[firstNonWs] == 0x0A ||
            bytes[firstNonWs] == 0x0D)) {
      firstNonWs++;
    }
    if (firstNonWs < bytes.length) {
      final prefix = String.fromCharCodes(
        bytes.sublist(
          firstNonWs,
          (firstNonWs + 16).clamp(firstNonWs, bytes.length),
        ),
      ).toLowerCase();
      if (prefix.startsWith('<!doctype') ||
          prefix.startsWith('<html') ||
          prefix.startsWith('<?xml') ||
          prefix.startsWith('{"')) {
        return const AudioHeaderInspection.rejected('音频链接已失效或返回异常内容');
      }
    }

    // 3. 识别常见未加密音频魔数。
    // FLAC: "fLaC"
    if (bytes[0] == 0x66 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x61 &&
        bytes[3] == 0x43) {
      return const AudioHeaderInspection.valid('flac');
    }
    // MP3 ID3v2: "ID3"
    if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) {
      return const AudioHeaderInspection.valid('mp3');
    }
    // Ogg: "OggS"
    if (bytes[0] == 0x4F &&
        bytes[1] == 0x67 &&
        bytes[2] == 0x67 &&
        bytes[3] == 0x53) {
      return const AudioHeaderInspection.valid('ogg');
    }
    // WAV: "RIFF....WAVE"
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x41 &&
        bytes[10] == 0x56 &&
        bytes[11] == 0x45) {
      return const AudioHeaderInspection.valid('wav');
    }
    // MP4 / M4A: "....ftyp"
    if (bytes.length >= 8 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return const AudioHeaderInspection.valid('m4a');
    }
    // 裸 MPEG 音频帧同步字（常见无 ID3 头 MP3）：0xFF + (0xE0 掩码) 且非全 0xFF 填充。
    if (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0 && bytes[1] != 0xFF) {
      return const AudioHeaderInspection.valid('mp3');
    }

    // 未命中上述特定头但非已知错误/加密格式：放行，由扩展名推断链路兜底。
    return const AudioHeaderInspection.valid();
  }

  /// 规范化音频扩展名（小写、去前导点、校验白名单）。
  static String? normalizeAudioExtension(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    var cleaned = raw.trim().toLowerCase();
    if (cleaned.startsWith('.')) cleaned = cleaned.substring(1);
    if (cleaned == 'mpeg') cleaned = 'mp3';
    if (cleaned == 'mp4') cleaned = 'm4a';
    return supportedAudioExtensions.contains(cleaned) ? cleaned : null;
  }

  /// 综合文件头魔数 > 服务端 extName > URL 路径 > Content-Type > 音质档位推断最终扩展名。
  static String resolveAudioFormat({
    String? detectedByHeader,
    String? serverExtName,
    String? streamUrl,
    String? contentType,
    required String effectiveQuality,
  }) {
    final fromHeader = normalizeAudioExtension(detectedByHeader);
    if (fromHeader != null) return fromHeader;

    final fromServer = normalizeAudioExtension(serverExtName);
    if (fromServer != null) return fromServer;

    if (streamUrl != null && streamUrl.isNotEmpty) {
      final uri = Uri.tryParse(streamUrl);
      final path = uri?.path ?? streamUrl;
      final dot = path.lastIndexOf('.');
      if (dot > 0 && dot < path.length - 1) {
        final ext = normalizeAudioExtension(path.substring(dot + 1));
        if (ext != null) return ext;
      }
    }

    if (contentType != null && contentType.isNotEmpty) {
      final lower = contentType.toLowerCase();
      if (lower.contains('flac')) return 'flac';
      if (lower.contains('mpeg') || lower.contains('mp3')) return 'mp3';
      if (lower.contains('mp4') || lower.contains('m4a') || lower.contains('aac')) {
        return 'm4a';
      }
      if (lower.contains('ogg')) return 'ogg';
      if (lower.contains('wav')) return 'wav';
    }

    switch (effectiveQuality.toLowerCase()) {
      case 'flac':
      case 'high':
      case 'viper_tape':
        return 'flac';
      default:
        return 'mp3';
    }
  }

  /// 读取持久化任务索引。
  Future<List<SongDownloadItem>> loadTasks() async {
    try {
      final file = await _indexFile();
      if (!await file.exists()) return const <SongDownloadItem>[];
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return const <SongDownloadItem>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <SongDownloadItem>[];
      final items = <SongDownloadItem>[];
      for (final entry in decoded) {
        if (entry is Map) {
          try {
            items.add(
              SongDownloadItem.fromJson(Map<String, dynamic>.from(entry)),
            );
          } catch (e) {
            debugPrint('[SongDownloadStorage] 跳过损坏任务记录: $e');
          }
        }
      }
      return items;
    } catch (e) {
      debugPrint('[SongDownloadStorage] 加载下载索引失败: $e');
      return const <SongDownloadItem>[];
    }
  }

  /// 原子写入任务索引 JSON（串行排队 + 写 `.tmp` 后 rename，避免并发写入竞态或崩溃破坏索引）。
  Future<void> saveTasks(List<SongDownloadItem> tasks) {
    final snapshot = List<SongDownloadItem>.of(tasks);
    final next = _saveQueue.then((_) => _writeTasksAtomically(snapshot));
    _saveQueue = next.catchError((_) {});
    return next;
  }

  /// 等待所有已排队的索引落盘任务完成（便于测试与关闭前落盘校验）。
  Future<void> flushPendingSaves() => _saveQueue;

  Future<void> _writeTasksAtomically(List<SongDownloadItem> tasks) async {
    try {
      final file = await _indexFile();
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }
      final tmp = File('${file.path}.tmp');
      final payload = jsonEncode(tasks.map((t) => t.toJson()).toList());
      await tmp.writeAsString(payload, flush: true);
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        // Windows 上目标文件已存在时 rename 可能抛异常，先删再重命名。
        if (await file.exists()) {
          await file.delete();
        }
        await tmp.rename(file.path);
      }
    } catch (e) {
      debugPrint('[SongDownloadStorage] 保存下载索引失败: $e');
    }
  }

  Future<File> _indexFile() async {
    final dir = _indexDirProvider != null
        ? await _indexDirProvider()
        : await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_indexFileName');
  }

  /// 安全删除本地文件（忽略不存在或权限错误）。
  Future<void> deleteFileIfExists(String? path) async {
    if (path == null || path.isEmpty) return;
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      debugPrint('[SongDownloadStorage] 删除文件失败($path): $e');
    }
  }

  /// 格式化字节数为人类可读文本（如 `32.4 MB` / `850 KB`）。
  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      final mb = bytes / (1024 * 1024);
      return mb >= 100
          ? '${mb.toStringAsFixed(0)} MB'
          : '${mb.toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// 格式化实时下载速度（如 `2.4 MB/s` / `480 KB/s`）。
  static String formatSpeed(double bytesPerSec) {
    if (bytesPerSec <= 0 || !bytesPerSec.isFinite) return '';
    if (bytesPerSec < 1024) return '${bytesPerSec.toStringAsFixed(0)} B/s';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }
}

/// 音质枚举便捷扩展（保持对 `AudioQuality` 定义零侵入）。
extension DownloadAudioQualityX on AudioQuality {
  String get downloadHint => downloadQualityFormatHint(this);
}
