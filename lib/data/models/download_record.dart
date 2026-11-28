import '../../core/services/remote/remote_storage_config.dart';
import '../../providers/player_provider.dart' show AudioQuality;
import '../../services/kugou_api/kugou_models.dart' show KugouQuality;
import 'song.dart';

/// 下载任务状态。
enum DownloadTaskStatus {
  /// 已入队，等待空闲下载槽位。
  queued,

  /// 正在调用播放取流接口解析未加密音频直链。
  resolving,

  /// 正在流式写入本地文件。
  downloading,

  /// 已暂停（保留 `.part` 临时文件，支持断点续传）。
  paused,

  /// 下载完成且音频文件已落盘校验。
  completed,

  /// 下载失败（可重试）。
  failed,

  /// 用户手动取消（可重新发起下载或删除记录）。
  cancelled,
}

/// 解析音质代号（兼容 `'128'`/`'320'`/`'flac'`/`'high'`/`'viper_tape'` 及历史别名）。
AudioQuality? tryParseDownloadQuality(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final normalized = raw.trim().toLowerCase();
  const aliasMap = <String, String>{
    'standard': '128',
    'hq': '320',
    'sq': 'flac',
    'lossless': 'flac',
    'hires': 'high',
    'hi-res': 'high',
    'master': 'viper_tape',
  };
  final target = aliasMap[normalized] ?? normalized;
  for (final q in AudioQuality.values) {
    if (q.value == target || q.name == target) {
      return q;
    }
  }
  return null;
}

/// 解析音质代号，未识别时回退到 [AudioQuality.high]。
AudioQuality parseDownloadQuality(String? raw) =>
    tryParseDownloadQuality(raw) ?? AudioQuality.high;

/// 各下载音质的友好说明文案（用于音质选择弹层副标题）。
String downloadQualityFormatHint(AudioQuality quality) {
  switch (quality) {
    case AudioQuality.standard:
      return '128 kbps · MP3';
    case AudioQuality.high:
      return '320 kbps · MP3';
    case AudioQuality.flac:
      return 'FLAC · 无损音质';
    case AudioQuality.hires:
      return '24-bit FLAC · 高解析度';
    case AudioQuality.viper:
      return 'FLAC · 蝰蛇母带';
  }
}

/// 音质简短徽章文本（用于列表标签与紧凑胶囊）。
String downloadQualityBadgeText(String qualityValue) {
  switch (qualityValue.toLowerCase()) {
    case '128':
      return '标准';
    case '320':
      return 'HQ';
    case 'flac':
      return 'SQ';
    case 'high':
      return 'Hi-Res';
    case 'viper_tape':
      return '母带';
    default:
      return KugouQuality.labelOf(qualityValue);
  }
}

/// 单曲某个音质档位的权益与大小探测结果（来自 `/privilege/lite`）。
class DownloadQualityOption {
  const DownloadQualityOption({
    required this.quality,
    this.exists,
    this.obtainable,
    this.needVip = false,
    this.requireVipType,
    this.sizeText,
    this.sizeBytes,
  });

  final AudioQuality quality;

  /// 服务端是否明确存在该档位音源；`null` 表示尚未探测或接口未返回该字段。
  final bool? exists;

  /// 当前账号是否可获取；`null` 表示未知。
  final bool? obtainable;

  final bool needVip;
  final String? requireVipType;
  final String? sizeText;
  final int? sizeBytes;

  /// 面向用户的权限标签（如 `VIP` / `超级VIP` / `暂无音源`），无需额外标注时为 `null`。
  String? get badgeLabel {
    if (exists == false) return '暂无音源';
    if (needVip) {
      switch (requireVipType) {
        case 'suvip':
          return '超级VIP';
        case 'concept':
          return '概念VIP';
        default:
          return 'VIP';
      }
    }
    return null;
  }
}

/// 单曲加入下载队列的判定结果类型。
enum DownloadEnqueueState {
  /// 已新建任务并开始/排队下载。
  enqueued,

  /// 复用既有失败/暂停/取消/缺失文件记录并重新开始。
  restarted,

  /// 该歌曲所选音质已在队列或下载中。
  alreadyActive,

  /// 该歌曲所选音质已下载且文件存在。
  alreadyCompleted,

  /// 歌曲不支持下载（如本地音频或缺少有效 hash）。
  unsupported,
}

/// 单曲入队返回结果。
class DownloadEnqueueResult {
  const DownloadEnqueueResult({
    required this.state,
    required this.message,
    this.item,
  });

  final DownloadEnqueueState state;
  final String message;
  final SongDownloadItem? item;

  bool get isStarted =>
      state == DownloadEnqueueState.enqueued ||
      state == DownloadEnqueueState.restarted;
}

/// 批量加入下载队列的结果汇总。
class DownloadBatchResult {
  const DownloadBatchResult({
    required this.startedCount,
    required this.alreadyCompletedCount,
    required this.alreadyActiveCount,
    required this.unsupportedCount,
  });

  final int startedCount;
  final int alreadyCompletedCount;
  final int alreadyActiveCount;
  final int unsupportedCount;

  String get summaryMessage {
    if (startedCount > 0) {
      final skipped = <String>[];
      if (alreadyCompletedCount > 0) skipped.add('$alreadyCompletedCount 首已下载');
      if (alreadyActiveCount > 0) skipped.add('$alreadyActiveCount 首下载中');
      if (unsupportedCount > 0) skipped.add('$unsupportedCount 首不支持');
      if (skipped.isEmpty) {
        return '已加入 $startedCount 首歌曲到下载队列';
      }
      return '已加入 $startedCount 首下载（跳过 ${skipped.join('、')}）';
    }
    if (alreadyCompletedCount > 0 && alreadyActiveCount == 0) {
      return '所选歌曲该音质均已下载';
    }
    if (alreadyActiveCount > 0 && alreadyCompletedCount == 0) {
      return '所选歌曲已在下载队列中';
    }
    if (alreadyCompletedCount > 0 || alreadyActiveCount > 0) {
      return '所选歌曲均已下载或正在队列中';
    }
    return '没有可下载的在线歌曲';
  }
}

/// 一条歌曲下载任务与记录（持久化于应用支持目录 JSON 索引）。
class SongDownloadItem {
  const SongDownloadItem({
    required this.id,
    required this.song,
    required this.requestedQuality,
    this.actualQuality,
    required this.status,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.speedBytesPerSec = 0,
    this.filePath,
    this.fileName,
    this.format,
    this.error,
    required this.createdAt,
    this.completedAt,
  });

  /// 按 `(songId, requestedQuality)` 生成稳定去重键；云盘歌曲独立按原文件去重。
  static String buildTaskId(
    String songId,
    AudioQuality quality, {
    bool isCloud = false,
  }) {
    final normalizedId = songId.trim().toLowerCase();
    if (isCloud) return '${normalizedId}__cloud_orig';
    return '${normalizedId}__${quality.value}';
  }

  final String id;

  /// 在线或云盘歌曲元数据快照。
  final Song song;

  /// 用户点击下载时显式选定的音质（独立于播放器当前播放音质）。
  final AudioQuality requestedQuality;

  /// 播放取流接口实际返回的音质代号（如 `'flac'` / `'320'` / `'128'` / `'high'`）。
  final String? actualQuality;

  final DownloadTaskStatus status;

  /// 已写入字节数。
  final int receivedBytes;

  /// 文件总字节数，`<= 0` 表示未知。
  final int totalBytes;

  /// 实时下载速率（字节/秒，仅内存运行态使用，不落盘）。
  final double speedBytesPerSec;

  /// 完成后本地音频文件绝对路径。
  final String? filePath;

  /// 落盘文件名（含扩展名）。
  final String? fileName;

  /// 实际音频格式扩展名（小写无点，如 `'flac'` / `'mp3'` / `'m4a'` / `'ogg'`）。
  final String? format;

  /// 失败提示文案。
  final String? error;

  final DateTime createdAt;
  final DateTime? completedAt;

  String get songId => song.id;

  bool get isCloudOriginal => song.isCloud;

  /// 0.0~1.0 下载进度；已完成恒返回 1.0，总大小未知返回 `null`。
  double? get progress {
    if (status == DownloadTaskStatus.completed) return 1.0;
    if (totalBytes <= 0) return null;
    return (receivedBytes.clamp(0, totalBytes) / totalBytes).clamp(0.0, 1.0);
  }

  /// 实际生效的音质代号：优先服务端回写音质，否则取请求音质。
  String get effectiveQualityValue {
    final actual = actualQuality;
    if (actual != null && actual.isNotEmpty) return actual;
    return requestedQuality.value;
  }

  /// 中文音质展示名称。
  String get qualityLabel {
    if (isCloudOriginal && (actualQuality == null || actualQuality!.isEmpty)) {
      return '云盘原文件';
    }
    return KugouQuality.labels[effectiveQualityValue] ?? requestedQuality.label;
  }

  /// 是否发生了音质降级（例如选择无损但该曲仅提供 320k/128k）。
  bool get isDowngraded =>
      !isCloudOriginal &&
      actualQuality != null &&
      actualQuality!.isNotEmpty &&
      actualQuality != requestedQuality.value;

  bool get isCompleted => status == DownloadTaskStatus.completed;
  bool get isPaused => status == DownloadTaskStatus.paused;
  bool get isFailed => status == DownloadTaskStatus.failed;
  bool get isCancelled => status == DownloadTaskStatus.cancelled;

  bool get isRunning =>
      status == DownloadTaskStatus.resolving ||
      status == DownloadTaskStatus.downloading;

  bool get isInFlight =>
      status == DownloadTaskStatus.queued ||
      status == DownloadTaskStatus.resolving ||
      status == DownloadTaskStatus.downloading;

  bool get isActive => isInFlight || isPaused;

  bool get canPause => isInFlight;
  bool get canResume => isPaused;
  bool get canRetry => isFailed || isCancelled;
  bool get canCancel => isActive;

  int get effectiveSizeBytes => totalBytes > 0 ? totalBytes : receivedBytes;

  /// 生成用于本地离线播放的 [Song] 对象：
  /// 走本地文件路径播放，同时保留原始歌曲 hash、封面、专辑与 `albumAudioId`
  /// 以便歌词匹配与封面展示保持连贯。
  Song toLocalPlaybackSong() {
    return song.copyWith(
      isOnline: false,
      localPath: filePath,
      quality: effectiveQualityValue,
      clearUrl: true,
      isCloud: false,
      remoteType: SongRemoteType.none,
    );
  }

  SongDownloadItem copyWith({
    String? id,
    Song? song,
    AudioQuality? requestedQuality,
    String? actualQuality,
    DownloadTaskStatus? status,
    int? receivedBytes,
    int? totalBytes,
    double? speedBytesPerSec,
    String? filePath,
    String? fileName,
    String? format,
    String? error,
    DateTime? createdAt,
    DateTime? completedAt,
    bool clearActualQuality = false,
    bool clearFilePath = false,
    bool clearFileName = false,
    bool clearFormat = false,
    bool clearError = false,
    bool clearCompletedAt = false,
  }) {
    return SongDownloadItem(
      id: id ?? this.id,
      song: song ?? this.song,
      requestedQuality: requestedQuality ?? this.requestedQuality,
      actualQuality: clearActualQuality
          ? null
          : (actualQuality ?? this.actualQuality),
      status: status ?? this.status,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
      filePath: clearFilePath ? null : (filePath ?? this.filePath),
      fileName: clearFileName ? null : (fileName ?? this.fileName),
      format: clearFormat ? null : (format ?? this.format),
      error: clearError ? null : (error ?? this.error),
      createdAt: createdAt ?? this.createdAt,
      completedAt: clearCompletedAt ? null : (completedAt ?? this.completedAt),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'song': song.toJson(),
      'requestedQuality': requestedQuality.value,
      'actualQuality': actualQuality,
      'status': status.name,
      'receivedBytes': receivedBytes,
      'totalBytes': totalBytes,
      'filePath': filePath,
      'fileName': fileName,
      'format': format,
      'error': error,
      'createdAt': createdAt.toIso8601String(),
      'completedAt': completedAt?.toIso8601String(),
    };
  }

  factory SongDownloadItem.fromJson(Map<String, dynamic> json) {
    final rawSong = json['song'];
    if (rawSong is! Map) {
      throw const FormatException('SongDownloadItem JSON 缺少有效 song 对象');
    }
    final song = Song.fromJson(Map<String, dynamic>.from(rawSong));
    final requestedQuality = parseDownloadQuality(
      json['requestedQuality'] as String?,
    );
    final rawStatus = json['status'] as String?;
    final status = DownloadTaskStatus.values.firstWhere(
      (s) => s.name == rawStatus,
      orElse: () => DownloadTaskStatus.failed,
    );
    final rawId = json['id'] as String?;
    final id = (rawId != null && rawId.isNotEmpty)
        ? rawId
        : buildTaskId(song.id, requestedQuality, isCloud: song.isCloud);

    DateTime? parseTime(Object? raw) {
      if (raw is String && raw.isNotEmpty) return DateTime.tryParse(raw);
      if (raw is num) {
        return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
      }
      return null;
    }

    String? nonEmpty(Object? raw) {
      if (raw is String && raw.trim().isNotEmpty) return raw;
      return null;
    }

    return SongDownloadItem(
      id: id,
      song: song,
      requestedQuality: requestedQuality,
      actualQuality: nonEmpty(json['actualQuality']),
      status: status,
      receivedBytes: (json['receivedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      speedBytesPerSec: 0,
      filePath: nonEmpty(json['filePath']),
      fileName: nonEmpty(json['fileName']),
      format: nonEmpty(json['format'])?.toLowerCase(),
      error: nonEmpty(json['error']),
      createdAt: parseTime(json['createdAt']) ?? DateTime.now(),
      completedAt: parseTime(json['completedAt']),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SongDownloadItem &&
          runtimeType == other.runtimeType &&
          id == other.id;

  @override
  int get hashCode => id.hashCode;
}
