import 'dart:async';

import 'package:dpad/dpad.dart';
import 'package:m3e_core/m3e_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../core/build_flags.dart';
import '../../core/layout/adaptive_navigator.dart';
import '../../core/remote/tv_sheet_focus.dart';
import '../../core/theme/app_dimens.dart';
import '../../core/utils/app_haptics.dart';
import '../../core/utils/app_toast.dart';
import '../../data/models/download_record.dart';
import '../../data/models/song.dart';
import '../../data/repositories/settings_repository.dart';
import '../../providers/download_provider.dart';
import '../../providers/player_provider.dart' show AudioQuality;
import '../../widgets/smart_artwork_image.dart';
import 'download_manager_page.dart';

/// 单曲下载音质选择弹层。
///
/// 始终由用户显式选择本次下载的目标音质（**不跟随播放器当前播放音质**），
/// 异步加载 `/privilege/lite` 展示各音质的体积与 VIP 状态，确认后通过播放取流
/// 链路下载未加密的 MP3 / FLAC 音频文件。
///
/// 返回 `true` 表示用户已选定音质并提交下载任务；返回 `false` 表示取消或未入队。
Future<bool> showDownloadQualitySheet(BuildContext context, Song song) async {
  if (!song.isOnline || song.id.trim().isEmpty) {
    showToast('本地歌曲无需下载');
    return false;
  }
  final downloadProvider = Provider.of<DownloadProvider?>(
    context,
    listen: false,
  );
  if (downloadProvider == null) {
    showToast('下载服务暂未就绪');
    return false;
  }

  final started = await showM3EModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
    builder: (sheetContext) => _DownloadQualitySheet(
      songs: <Song>[song],
      parentContext: context,
    ),
  );
  return started ?? false;
}

/// 批量歌曲下载音质选择弹层（用于歌单多选、云盘多选等场景）。
///
/// 返回 `true` 表示用户已选定音质并提交下载任务；返回 `false` 表示取消。
Future<bool> showBatchDownloadQualitySheet(
  BuildContext context,
  List<Song> songs,
) async {
  final onlineSongs = songs
      .where((s) => s.isOnline && s.id.trim().isNotEmpty)
      .toList(growable: false);
  if (onlineSongs.isEmpty) {
    showToast('没有可下载的在线歌曲');
    return false;
  }
  if (onlineSongs.length == 1) {
    return showDownloadQualitySheet(context, onlineSongs.first);
  }
  final downloadProvider = Provider.of<DownloadProvider?>(
    context,
    listen: false,
  );
  if (downloadProvider == null) {
    showToast('下载服务暂未就绪');
    return false;
  }

  final started = await showM3EModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
    builder: (sheetContext) => _DownloadQualitySheet(
      songs: onlineSongs,
      parentContext: context,
    ),
  );
  return started ?? false;
}

class _DownloadQualitySheet extends StatefulWidget {
  const _DownloadQualitySheet({
    required this.songs,
    required this.parentContext,
  });

  final List<Song> songs;
  final BuildContext parentContext;

  bool get isBatch => songs.length > 1;
  Song get primarySong => songs.first;
  bool get isCloudOnly => songs.every((s) => s.isCloud);

  @override
  State<_DownloadQualitySheet> createState() => _DownloadQualitySheetState();
}

class _DownloadQualitySheetState extends State<_DownloadQualitySheet> {
  final FocusNode _firstOptionFocus = FocusNode(
    debugLabel: 'download_quality_first',
  );

  Map<AudioQuality, DownloadQualityOption> _probed =
      const <AudioQuality, DownloadQualityOption>{};
  bool _probing = false;
  bool _viperTapeEnabled = false;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMetadata());
  }

  @override
  void dispose() {
    _firstOptionFocus.dispose();
    super.dispose();
  }

  Future<void> _loadMetadata() async {
    try {
      final viperEnabled = await SettingsRepository()
          .getViperTapeQualityEnabled();
      if (mounted) {
        setState(() => _viperTapeEnabled = viperEnabled);
      }
    } catch (_) {}

    if (widget.isBatch || widget.isCloudOnly) return;
    if (mounted) setState(() => _probing = true);
    try {
      final provider = context.read<DownloadProvider>();
      final probed = await provider.probeSongQualities(widget.primarySong);
      if (mounted) {
        setState(() {
          _probed = probed;
          _probing = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _probing = false);
    }
  }

  List<AudioQuality> get _qualityChoices {
    final includeViper =
        _viperTapeEnabled || (_probed[AudioQuality.viper]?.exists == true);
    return <AudioQuality>[
      AudioQuality.standard,
      AudioQuality.high,
      AudioQuality.flac,
      AudioQuality.hires,
      if (includeViper) AudioQuality.viper,
    ];
  }

  Future<void> _pickQuality(AudioQuality quality) async {
    if (_submitting) return;
    _submitting = true;
    AppHaptics.click(HapticCategory.control);
    final provider = context.read<DownloadProvider>();
    if (widget.isBatch) {
      final summary = await provider.enqueueBatch(
        widget.songs,
        quality: quality,
      );
      if (mounted) Navigator.pop(context, true);
      showToast(summary.summaryMessage, long: true);
      return;
    }
    final result = await provider.enqueue(
      widget.primarySong,
      quality: quality,
    );
    if (mounted) Navigator.pop(context, result.isStarted);
    showToast(result.message);
  }

  void _openDownloadManager() {
    Navigator.pop(context, false);
    if (!widget.parentContext.mounted) return;
    AdaptiveNav.openDetail(
      widget.parentContext,
      (_) => const DownloadManagerPage(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final downloads = context.watch<DownloadProvider>();

    final content = SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.none,
          AppSpacing.lg,
          AppSpacing.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(cs, tt),
            const Gap(AppSpacing.md),
            Row(
              children: [
                Text(
                  widget.isCloudOnly ? '下载音源' : '选择下载音质',
                  style: tt.labelLarge?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (_probing)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: cs.primary,
                        ),
                      ),
                      const Gap(AppSpacing.xs),
                      Text(
                        '读取大小…',
                        style: tt.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
            const Gap(AppSpacing.sm),
            Container(
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: AppRadius.lgAll,
              ),
              clipBehavior: Clip.antiAlias,
              child: widget.isCloudOnly
                  ? _buildCloudOptionRow(cs, tt, downloads)
                  : _buildQualityList(cs, tt, downloads),
            ),
            const Gap(AppSpacing.md),
            Row(
              children: [
                Icon(
                  Icons.verified_outlined,
                  size: 15,
                  color: cs.onSurfaceVariant,
                ),
                const Gap(AppSpacing.xs),
                Expanded(
                  child: Text(
                    '通过播放取流下载未加密音频，若所选音质不可用将自动回退最高可用档位',
                    style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const Gap(AppSpacing.xs),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _openDownloadManager,
                icon: const Icon(Icons.download_for_offline_outlined, size: 18),
                label: Text(
                  downloads.activeCount > 0
                      ? '下载管理 (${downloads.activeCount})'
                      : '查看下载管理',
                ),
              ),
            ),
          ],
        ),
      ),
    );

    if (kTvBuild) {
      return TvSheetFocus(targetNode: _firstOptionFocus, child: content);
    }
    return content;
  }

  Widget _buildHeader(ColorScheme cs, TextTheme tt) {
    if (widget.isBatch) {
      return Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: AppRadius.mdAll,
            ),
            child: Icon(
              Icons.download_rounded,
              color: cs.onPrimaryContainer,
            ),
          ),
          const Gap(AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '批量下载 ${widget.songs.length} 首歌曲',
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const Gap(AppSpacing.xxs),
                Text(
                  '请为本次批量下载统一选择目标音质',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final song = widget.primarySong;
    return Row(
      children: [
        SmartArtworkImage(
          artworkUri: song.artworkUri,
          fallbackFilePath: song.localPath,
          songId: song.id,
          size: 48,
          borderRadius: AppRadius.sm,
        ),
        const Gap(AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                song.displayName,
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const Gap(AppSpacing.xxs),
              Text(
                song.album.isNotEmpty
                    ? '${song.artist} - ${song.album}'
                    : song.artist,
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildCloudOptionRow(
    ColorScheme cs,
    TextTheme tt,
    DownloadProvider downloads,
  ) {
    final existing = widget.isBatch
        ? null
        : downloads.taskFor(widget.primarySong, AudioQuality.flac);
    final row = _QualityOptionTile(
      icon: Icons.cloud_download_outlined,
      title: '云盘原文件',
      subtitle: '直接通过云盘播放直链下载上传时的原始音频文件',
      trailingBadge: _statusBadgeFor(cs, tt, existing),
      onTap: () => _pickQuality(AudioQuality.flac),
    );
    if (kTvBuild) {
      return DpadFocusable(
        focusNode: _firstOptionFocus,
        onSelect: () => _pickQuality(AudioQuality.flac),
        child: row,
      );
    }
    return row;
  }

  Widget _buildQualityList(
    ColorScheme cs,
    TextTheme tt,
    DownloadProvider downloads,
  ) {
    final choices = _qualityChoices;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < choices.length; i++) ...[
          if (i > 0)
            Divider(
              height: 1,
              indent: 56,
              endIndent: AppSpacing.lg,
              color: cs.outlineVariant.withValues(alpha: 0.45),
            ),
          _buildQualityRow(
            cs: cs,
            tt: tt,
            quality: choices[i],
            downloads: downloads,
            isFirst: i == 0,
          ),
        ],
      ],
    );
  }

  Widget _buildQualityRow({
    required ColorScheme cs,
    required TextTheme tt,
    required AudioQuality quality,
    required DownloadProvider downloads,
    required bool isFirst,
  }) {
    final info = _probed[quality];
    final existing = widget.isBatch
        ? null
        : downloads.taskFor(widget.primarySong, quality);
    final unavailable = info?.exists == false;
    final subtitleParts = <String>[
      downloadQualityFormatHint(quality),
      if (info?.sizeText != null) info!.sizeText!,
    ];

    final statusBadge = _statusBadgeFor(cs, tt, existing);
    final badgeWidgets = <Widget>[
      if (info?.badgeLabel != null)
        _buildPill(
          text: info!.badgeLabel!,
          background: unavailable
              ? cs.surfaceContainerHigh
              : cs.secondaryContainer,
          foreground: unavailable
              ? cs.onSurfaceVariant
              : cs.onSecondaryContainer,
          tt: tt,
        ),
      if (statusBadge != null) ...[
        if (info?.badgeLabel != null) const Gap(AppSpacing.xs),
        statusBadge,
      ],
    ];

    final row = _QualityOptionTile(
      icon: _iconForQuality(quality),
      title: quality.label,
      subtitle: subtitleParts.join(' · '),
      dimmed: unavailable,
      trailingBadge: badgeWidgets.isEmpty
          ? Icon(
              Icons.download_rounded,
              size: 20,
              color: unavailable
                  ? cs.onSurfaceVariant.withValues(alpha: 0.4)
                  : cs.primary,
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: badgeWidgets,
            ),
      onTap: () => _pickQuality(quality),
    );

    if (kTvBuild) {
      return DpadFocusable(
        focusNode: isFirst ? _firstOptionFocus : null,
        onSelect: () => _pickQuality(quality),
        child: row,
      );
    }
    return row;
  }

  Widget? _statusBadgeFor(
    ColorScheme cs,
    TextTheme tt,
    SongDownloadItem? existing,
  ) {
    if (existing == null) return null;
    switch (existing.status) {
      case DownloadTaskStatus.completed:
        return _buildPill(
          text: '已下载',
          background: cs.primaryContainer,
          foreground: cs.onPrimaryContainer,
          tt: tt,
        );
      case DownloadTaskStatus.queued:
      case DownloadTaskStatus.resolving:
      case DownloadTaskStatus.downloading:
        return _buildPill(
          text: '下载中',
          background: cs.tertiaryContainer,
          foreground: cs.onTertiaryContainer,
          tt: tt,
        );
      case DownloadTaskStatus.paused:
        return _buildPill(
          text: '已暂停',
          background: cs.surfaceContainerHigh,
          foreground: cs.onSurfaceVariant,
          tt: tt,
        );
      case DownloadTaskStatus.failed:
      case DownloadTaskStatus.cancelled:
        return null;
    }
  }

  Widget _buildPill({
    required String text,
    required Color background,
    required Color foreground,
    required TextTheme tt,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xxs,
      ),
      decoration: ShapeDecoration(
        color: background,
        shape: const StadiumBorder(),
      ),
      child: Text(
        text,
        style: tt.labelSmall?.copyWith(
          color: foreground,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  IconData _iconForQuality(AudioQuality quality) {
    switch (quality) {
      case AudioQuality.standard:
        return Icons.audiotrack_outlined;
      case AudioQuality.high:
        return Icons.high_quality_outlined;
      case AudioQuality.flac:
        return Icons.album_outlined;
      case AudioQuality.hires:
        return Icons.hd_outlined;
      case AudioQuality.viper:
        return Icons.auto_awesome_outlined;
    }
  }
}

class _QualityOptionTile extends StatelessWidget {
  const _QualityOptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.trailingBadge,
    this.dimmed = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final Widget? trailingBadge;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final titleColor = dimmed
        ? cs.onSurface.withValues(alpha: 0.45)
        : cs.onSurface;
    final subColor = dimmed
        ? cs.onSurfaceVariant.withValues(alpha: 0.45)
        : cs.onSurfaceVariant;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 22,
              color: dimmed ? cs.onSurfaceVariant.withValues(alpha: 0.45) : cs.primary,
            ),
            const Gap(AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: tt.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: titleColor,
                    ),
                  ),
                  const Gap(AppSpacing.xxs),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodySmall?.copyWith(color: subColor),
                  ),
                ],
              ),
            ),
            if (trailingBadge != null) ...[
              const Gap(AppSpacing.sm),
              trailingBadge!,
            ],
          ],
        ),
      ),
    );
  }
}
