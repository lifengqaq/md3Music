import 'dart:async';
import 'dart:io';

import 'package:dpad/dpad.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:m3e_core/m3e_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/build_flags.dart';
import '../../core/layout/adaptive_navigator.dart';
import '../../core/layout/page_layout.dart';
import '../../core/services/folder_picker_service.dart';
import '../../core/services/song_download_storage.dart';
import '../../core/theme/app_dimens.dart';
import '../../core/utils/app_haptics.dart';
import '../../core/utils/app_toast.dart';
import '../../data/models/download_record.dart';
import '../../providers/download_provider.dart';
import '../../providers/library_provider.dart';
import '../../providers/player_provider.dart';
import '../../widgets/app_empty_state.dart';
import '../../widgets/playing_spectrum_indicator.dart';
import '../../widgets/smart_artwork_image.dart';
import '../../widgets/tv_folder_picker_sheet.dart';
import '../player/secondary_mini_player.dart';
import 'download_quality_sheet.dart';

/// 顶栏可复用的「下载管理」图标按钮（自带活跃下载数量徽标）。
///
/// 在「本地音乐」等页面直接挂载；若当前测试子树未注册 [DownloadProvider]，
/// 静默渲染无徽标图标，避免单测抛出 `ProviderNotFoundException`。
class DownloadManagerActionButton extends StatelessWidget {
  const DownloadManagerActionButton({super.key});

  @override
  Widget build(BuildContext context) {
    final downloads = Provider.of<DownloadProvider?>(context);
    final activeCount = downloads?.activeCount ?? 0;

    void openManager() {
      AdaptiveNav.openDetail(
        context,
        (_) => DownloadManagerPage(initialTab: activeCount > 0 ? 1 : 0),
      );
    }

    final cs = Theme.of(context).colorScheme;
    final iconWidget = Badge(
      isLabelVisible: activeCount > 0,
      backgroundColor: cs.primary,
      label: Text(
        activeCount > 99 ? '99+' : '$activeCount',
        style: TextStyle(
          color: cs.onPrimary,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
      child: Icon(
        activeCount > 0
            ? Icons.downloading_outlined
            : Icons.download_for_offline_outlined,
      ),
    );

    final button = IconButton(
      tooltip: '下载管理',
      icon: iconWidget,
      onPressed: openManager,
    );

    if (kTvBuild) {
      return DpadFocusable(
        debugLabel: 'download_manager_action',
        onSelect: openManager,
        child: button,
      );
    }
    return button;
  }
}

/// 歌曲下载管理页面（MD3E 视觉规范，复用全站 `PlayHistoryPage` / `CloudMusicPage` 同款框架）。
///
/// - **已下载**（Tab 0）：展示已落盘未加密 MP3/FLAC 曲目、音质与格式标签、体积统计、
///   一键离线播放、导出分享、重新选择其他音质下载与删除；
/// - **下载中**（Tab 1）：展示排队/解析/下载/暂停/失败任务，实时进度条与速率、
///   暂停/继续/重试/取消及批量控制。
class DownloadManagerPage extends StatefulWidget {
  const DownloadManagerPage({
    super.key,
    this.initialTab,
  });

  /// `0 = 已下载`，`1 = 下载中`；为 `null` 时有活跃下载自动落在「下载中」，否则「已下载」。
  final int? initialTab;

  @override
  State<DownloadManagerPage> createState() => _DownloadManagerPageState();
}

class _DownloadManagerPageState extends State<DownloadManagerPage> {
  late int _tabIndex;

  @override
  void initState() {
    super.initState();
    final provider = Provider.of<DownloadProvider?>(context, listen: false);
    _tabIndex =
        widget.initialTab ?? ((provider?.activeCount ?? 0) > 0 ? 1 : 0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final downloads = Provider.of<DownloadProvider?>(context, listen: false);
      if (downloads != null) {
        unawaited(downloads.ensureInitialized());
        unawaited(downloads.refreshStorageInfo());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final downloads = context.watch<DownloadProvider>();
    final completed = downloads.completedTasks;
    final queue = downloads.queueTasks;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          '下载管理',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        actions: [
          IconButton(
            tooltip: '下载目录与存储',
            icon: const Icon(Icons.folder_outlined),
            onPressed: () => _showStorageSheet(context, downloads),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(48),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.lg,
              vertical: AppSpacing.sm,
            ),
            child: M3EToggleButtonGroup(
              actions: [
                M3EToggleButtonGroupAction(
                  label: Text('已下载 (${completed.length})'),
                ),
                M3EToggleButtonGroupAction(
                  label: Text('下载中 (${queue.length})'),
                ),
              ],
              selectedIndex: _tabIndex,
              onSelectedIndexChanged: (index) {
                if (index != null && index != _tabIndex) {
                  setState(() => _tabIndex = index);
                }
              },
            ),
          ),
        ),
      ),
      body: ContentWidth(
        child: SecondaryMiniPlayerHost(
          child: !downloads.isInitialized
              ? const Center(child: M3ELoadingIndicator())
              : _tabIndex == 0
              ? _buildCompletedTab(context, downloads, completed)
              : _buildQueueTab(context, downloads, queue),
        ),
      ),
    );
  }

  // ==================== 已下载 Tab ====================

  Widget _buildCompletedTab(
    BuildContext context,
    DownloadProvider downloads,
    List<SongDownloadItem> completed,
  ) {
    if (completed.isEmpty) {
      return AppEmptyState(
        icon: Icons.download_done_rounded,
        title: '还没有已下载的歌曲',
        subtitle: '在歌曲菜单或播放页点击「下载」，选择所需音质即可保存未加密 MP3 / FLAC',
        action: downloads.queueCount > 0
            ? FilledButton.tonal(
                onPressed: () => setState(() => _tabIndex = 1),
                child: Text('查看下载队列 (${downloads.queueCount})'),
              )
            : null,
      );
    }

    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final totalText = SongDownloadStorage.formatBytes(
      downloads.totalCompletedBytes,
    );

    final listView = ListView.builder(
      padding: EdgeInsets.only(
        bottom: AppSpacing.lg + MediaQuery.paddingOf(context).bottom,
      ),
      itemCount: completed.length,
      itemBuilder: (context, index) => _CompletedDownloadRow(
        item: completed[index],
        onPlay: () => _playCompletedAt(context, completed, index),
        onMore: () => _showCompletedItemMenu(
          context,
          downloads,
          completed[index],
          () => _playCompletedAt(context, completed, index),
        ),
      ),
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.md,
            AppSpacing.lg,
            AppSpacing.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '共 ${completed.length} 首 · $totalText',
                      style: tt.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (downloads.downloadDirectoryPath != null)
                      Text(
                        downloads.downloadDirectoryPath!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tt.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant.withValues(alpha: 0.75),
                        ),
                      ),
                  ],
                ),
              ),
              const Gap(AppSpacing.sm),
              FilledButton.tonalIcon(
                onPressed: () => _playCompletedAt(context, completed, 0),
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: const Text('播放全部'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: kTvBuild
              ? DpadRegion(memoryKey: 'tv/download_completed', child: listView)
              : listView,
        ),
      ],
    );
  }

  Future<void> _playCompletedAt(
    BuildContext context,
    List<SongDownloadItem> items,
    int index,
  ) async {
    if (index < 0 || index >= items.length) return;
    final target = items[index];
    final path = target.filePath;
    if (path == null || path.isEmpty || !await File(path).exists()) {
      showToast('本地音频文件不存在，请重新下载', long: true);
      return;
    }
    if (!context.mounted) return;
    final songs = items
        .where((e) => e.filePath != null && e.filePath!.isNotEmpty)
        .map((e) => e.toLocalPlaybackSong())
        .toList(growable: false);
    final playIndex = songs.indexWhere((s) => s.localPath == path);
    if (playIndex < 0) return;
    unawaited(context.read<PlayerProvider>().playPlaylist(songs, playIndex));
  }

  void _showCompletedItemMenu(
    BuildContext pageContext,
    DownloadProvider downloads,
    SongDownloadItem item,
    VoidCallback onPlay,
  ) {
    final cs = Theme.of(pageContext).colorScheme;
    final tt = Theme.of(pageContext).textTheme;
    showM3EModalBottomSheet<void>(
      context: pageContext,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: cs.surfaceContainerLow,
      builder: (sheetCtx) {
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.lg,
                    AppSpacing.xs,
                    AppSpacing.lg,
                    AppSpacing.md,
                  ),
                  child: Row(
                    children: [
                      SmartArtworkImage(
                        artworkUri: item.song.artworkUri,
                        fallbackFilePath: item.filePath,
                        songId: item.songId,
                        size: 48,
                        borderRadius: AppRadius.sm,
                      ),
                      const Gap(AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.song.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const Gap(AppSpacing.xxs),
                            Text(
                              '${item.song.artist} · ${item.qualityLabel}'
                              '${item.format != null ? ' · ${item.format!.toUpperCase()}' : ''}'
                              ' · ${SongDownloadStorage.formatBytes(item.effectiveSizeBytes)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.play_arrow_rounded),
                  title: const Text('离线播放'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    onPlay();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.playlist_play_rounded),
                  title: const Text('下一首播放'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    pageContext.read<PlayerProvider>().insertAfterCurrent([
                      item.toLocalPlaybackSong(),
                    ]);
                    showToast('已加入下一首播放');
                  },
                ),
                if (!item.isCloudOriginal)
                  ListTile(
                    leading: const Icon(Icons.high_quality_outlined),
                    title: const Text('下载其他音质'),
                    subtitle: const Text('重新选择音质下载新版本，不覆盖当前文件'),
                    onTap: () {
                      Navigator.pop(sheetCtx);
                      showDownloadQualitySheet(pageContext, item.song);
                    },
                  ),
                if (!kTvBuild && item.filePath != null)
                  ListTile(
                    leading: const Icon(Icons.share_outlined),
                    title: const Text('导出 / 分享音频文件'),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      await _shareDownloadedFile(item);
                    },
                  ),
                if (item.filePath != null)
                  ListTile(
                    leading: const Icon(Icons.info_outline),
                    title: const Text('查看文件路径'),
                    subtitle: Text(
                      item.filePath!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      await Clipboard.setData(
                        ClipboardData(text: item.filePath!),
                      );
                      showToast('已复制文件路径');
                    },
                  ),
                ListTile(
                  leading: Icon(Icons.delete_outline, color: cs.error),
                  title: Text('删除下载', style: TextStyle(color: cs.error)),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _confirmDeleteCompleted(pageContext, downloads, item);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _shareDownloadedFile(SongDownloadItem item) async {
    final path = item.filePath;
    if (path == null || path.isEmpty || !await File(path).exists()) {
      showToast('文件不存在，无法导出');
      return;
    }
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(path)],
          subject: item.fileName ?? item.song.displayName,
        ),
      );
    } catch (e) {
      showToast('导出失败：$e', long: true);
    }
  }

  Future<void> _confirmDeleteCompleted(
    BuildContext pageContext,
    DownloadProvider downloads,
    SongDownloadItem item,
  ) async {
    var deleteLocalFile = true;
    final confirmed = await showDialog<bool>(
      context: pageContext,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              title: const Text('删除下载记录'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('确定移除「${item.song.displayName}」（${item.qualityLabel}）？'),
                  const Gap(AppSpacing.sm),
                  CheckboxListTile(
                    value: deleteLocalFile,
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text('同时删除本地音频文件'),
                    onChanged: (v) {
                      setDialogState(() => deleteLocalFile = v ?? true);
                    },
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogCtx, false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(dialogCtx, true),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  child: const Text('删除'),
                ),
              ],
            );
          },
        );
      },
    );
    if (confirmed != true) return;
    await downloads.removeTask(item.id, deleteFile: deleteLocalFile);
    showToast(deleteLocalFile ? '已删除下载与本地文件' : '已移除下载记录');
  }

  // ==================== 下载中 Tab ====================

  Widget _buildQueueTab(
    BuildContext context,
    DownloadProvider downloads,
    List<SongDownloadItem> queue,
  ) {
    if (queue.isEmpty) {
      return AppEmptyState(
        icon: Icons.downloading_outlined,
        title: '当前没有进行中的下载',
        subtitle: '在歌曲更多菜单或播放页点击「下载」后可在此查看进度',
        action: downloads.completedCount > 0
            ? FilledButton.tonal(
                onPressed: () => setState(() => _tabIndex = 0),
                child: Text('查看已下载 (${downloads.completedCount})'),
              )
            : null,
      );
    }

    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    final listView = ListView.builder(
      padding: EdgeInsets.only(
        bottom: AppSpacing.lg + MediaQuery.paddingOf(context).bottom,
      ),
      itemCount: queue.length,
      itemBuilder: (context, index) => _QueueDownloadRow(
        item: queue[index],
        onPause: () => downloads.pauseTask(queue[index].id),
        onResume: () => downloads.resumeTask(queue[index].id),
        onRetry: () => downloads.retryTask(queue[index].id),
        onCancelOrRemove: () async {
          final item = queue[index];
          if (item.canCancel) {
            await downloads.cancelTask(item.id);
          } else {
            await downloads.removeTask(item.id, deleteFile: true);
          }
        },
      ),
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.sm,
            AppSpacing.sm,
            AppSpacing.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '进行中 ${downloads.activeCount} · 暂停 ${downloads.pausedCount}'
                  '${downloads.failedCount > 0 ? ' · 失败 ${downloads.failedCount}' : ''}',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              if (downloads.hasActiveDownloads)
                TextButton(
                  onPressed: downloads.pauseAll,
                  child: const Text('全部暂停'),
                )
              else if (downloads.hasPausedDownloads)
                TextButton(
                  onPressed: downloads.resumeAll,
                  child: const Text('全部继续'),
                ),
              if (downloads.hasFailedDownloads)
                TextButton(
                  onPressed: () {
                    final n = downloads.retryAllFailed();
                    if (n > 0) showToast('已重试 $n 首任务');
                  },
                  child: const Text('重试失败'),
                ),
              if (queue.any((t) => t.isFailed || t.isCancelled))
                IconButton(
                  tooltip: '清除失败/已取消记录',
                  icon: const Icon(Icons.cleaning_services_outlined, size: 20),
                  onPressed: () async {
                    final n = await downloads.clearFailedAndCancelled();
                    if (n > 0) showToast('已清除 $n 条记录');
                  },
                ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: kTvBuild
              ? DpadRegion(memoryKey: 'tv/download_queue', child: listView)
              : listView,
        ),
      ],
    );
  }

  // ==================== 存储目录设置弹层 ====================

  void _showStorageSheet(BuildContext pageContext, DownloadProvider downloads) {
    final cs = Theme.of(pageContext).colorScheme;
    final tt = Theme.of(pageContext).textTheme;
    showM3EModalBottomSheet<void>(
      context: pageContext,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: cs.surfaceContainerLow,
      builder: (sheetCtx) {
        return Consumer<DownloadProvider>(
          builder: (ctx, dp, _) {
            final currentPath = dp.downloadDirectoryPath ?? '正在解析…';
            final hasCustom =
                dp.customDownloadDirectory != null &&
                dp.customDownloadDirectory!.isNotEmpty;
            return SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  AppSpacing.xs,
                  AppSpacing.lg,
                  AppSpacing.lg,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '下载目录与存储',
                      style: tt.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Gap(AppSpacing.md),
                    Container(
                      padding: const EdgeInsets.all(AppSpacing.md),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                        borderRadius: AppRadius.lgAll,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.folder_open_outlined,
                                size: 18,
                                color: cs.primary,
                              ),
                              const Gap(AppSpacing.xs),
                              Text(
                                hasCustom ? '当前保存目录（自定义）' : '当前保存目录（默认）',
                                style: tt.labelMedium?.copyWith(
                                  color: cs.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const Spacer(),
                              Text(
                                '${dp.completedCount} 首 · '
                                '${SongDownloadStorage.formatBytes(dp.totalCompletedBytes)}',
                                style: tt.labelSmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                          const Gap(AppSpacing.xs),
                          InkWell(
                            borderRadius: AppRadius.smAll,
                            onTap: () async {
                              await Clipboard.setData(
                                ClipboardData(text: currentPath),
                              );
                              showToast('已复制目录路径');
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: AppSpacing.xs,
                              ),
                              child: Text(
                                currentPath,
                                style: tt.bodySmall?.copyWith(
                                  color: cs.onSurface,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Gap(AppSpacing.md),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.drive_file_move_outlined),
                      title: const Text('更改下载目录'),
                      subtitle: const Text('选择可写入的本地文件夹用于保存后续下载'),
                      onTap: () async {
                        // TV 走内置遥控目录选择器（受 kTvBuild 门控，非 TV 包树摇剔除）；
                        // Android 手机走纯 material_ui 文件系统目录选择器（避免 SAF content:// 无法直写）；
                        // 桌面端走系统目录选择器。
                        final String? picked;
                        if (kTvBuild) {
                          picked = await pickFolderTv(
                            pageContext,
                            title: '选择歌曲下载目录',
                          );
                        } else if (!kIsWeb && Platform.isAndroid) {
                          picked = await _showAndroidDirectoryPickerSheet(
                            pageContext,
                            initialPath: dp.downloadDirectoryPath,
                          );
                        } else {
                          picked = await FolderPickerService.pickFolder();
                        }
                        if (picked == null) return;
                        if (FolderPickerService.isTreeUri(picked)) {
                          showToast('当前目录为系统授权 URI，请选择可直接写入的本地文件夹', long: true);
                          return;
                        }
                        final ok = await dp.setCustomDownloadDirectory(picked);
                        showToast(
                          ok ? '已更新下载目录' : '该目录不可写入，请更换其他文件夹',
                          long: true,
                        );
                      },
                    ),
                    if (hasCustom)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.restore),
                        title: const Text('恢复默认下载目录'),
                        onTap: () async {
                          await dp.setCustomDownloadDirectory(null);
                          showToast('已恢复默认下载目录');
                        },
                      ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.library_music_outlined),
                      title: const Text('同步到本地音乐库'),
                      subtitle: const Text('将下载目录加入扫描文件夹并刷新本地音乐'),
                      onTap: () async {
                        Navigator.pop(sheetCtx);
                        final dir = dp.downloadDirectoryPath;
                        if (dir == null || dir.isEmpty) return;
                        final library = pageContext.read<LibraryProvider>();
                        await library.addScanFolder(path: dir);
                        unawaited(library.loadLocalMusic());
                        showToast('已加入本地扫描目录并开始刷新');
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _CompletedDownloadRow extends StatelessWidget {
  const _CompletedDownloadRow({
    required this.item,
    required this.onPlay,
    required this.onMore,
  });

  final SongDownloadItem item;
  final VoidCallback onPlay;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final playbackState = context.select<PlayerProvider, (bool, bool)>((p) {
      final cur = p.currentSong;
      final isCur =
          cur != null &&
          ((item.filePath != null && cur.localPath == item.filePath) ||
              (cur.id == item.songId && !cur.isOnline));
      return (isCur, isCur && p.isPlaying);
    });
    final isCurrent = playbackState.$1;
    final isPlaying = playbackState.$2;

    final formatLabel = item.format?.toUpperCase();
    final qualityBadge = downloadQualityBadgeText(item.effectiveQualityValue);
    final sizeText = SongDownloadStorage.formatBytes(item.effectiveSizeBytes);

    final row = InkWell(
      onTap: () {
        AppHaptics.click(HapticCategory.listItem);
        onPlay();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          children: [
            SmartArtworkImage(
              artworkUri: item.song.artworkUri,
              fallbackFilePath: item.filePath,
              songId: item.songId,
              size: 52,
              borderRadius: AppRadius.sm,
            ),
            const Gap(AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.song.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.titleSmall?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: isCurrent ? cs.primary : cs.onSurface,
                    ),
                  ),
                  const Gap(AppSpacing.xxs),
                  Row(
                    children: [
                      _MetaPill(
                        text: formatLabel != null
                            ? '$qualityBadge · $formatLabel'
                            : qualityBadge,
                        background: cs.secondaryContainer,
                        foreground: cs.onSecondaryContainer,
                      ),
                      if (item.isDowngraded) ...[
                        const Gap(AppSpacing.xs),
                        _MetaPill(
                          text: '已降级',
                          background: cs.surfaceContainerHighest,
                          foreground: cs.onSurfaceVariant,
                        ),
                      ],
                      const Gap(AppSpacing.xs),
                      Expanded(
                        child: Text(
                          '${item.song.artist} · $sizeText',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: tt.labelSmall?.copyWith(
                            color: isCurrent
                                ? cs.primary.withValues(alpha: 0.75)
                                : cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (isCurrent) ...[
              const Gap(AppSpacing.xs),
              PlayingSpectrumIndicator(
                color: cs.primary,
                size: 14,
                isPlaying: isPlaying,
              ),
            ],
            IconButton(
              tooltip: '更多操作',
              icon: Icon(Icons.more_vert, size: 20, color: cs.onSurfaceVariant),
              onPressed: onMore,
            ),
          ],
        ),
      ),
    );

    if (kTvBuild) {
      return DpadFocusable(
        onSelect: onPlay,
        onLongSelect: onMore,
        child: row,
      );
    }
    return row;
  }
}

class _QueueDownloadRow extends StatelessWidget {
  const _QueueDownloadRow({
    required this.item,
    required this.onPause,
    required this.onResume,
    required this.onRetry,
    required this.onCancelOrRemove,
  });

  final SongDownloadItem item;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onRetry;
  final VoidCallback onCancelOrRemove;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final qualityBadge = item.isCloudOriginal
        ? '云盘'
        : downloadQualityBadgeText(item.effectiveQualityValue);

    final Widget statusSubtitle;
    switch (item.status) {
      case DownloadTaskStatus.queued:
        statusSubtitle = Text(
          '等待下载 · ${item.requestedQuality.label}',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        );
      case DownloadTaskStatus.resolving:
        statusSubtitle = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '正在通过播放取流解析 ${item.requestedQuality.label} 直链…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.bodySmall?.copyWith(color: cs.primary),
            ),
            const Gap(AppSpacing.xs),
            const M3ELinearWavyProgressIndicator(),
          ],
        );
      case DownloadTaskStatus.downloading:
        final receivedText = SongDownloadStorage.formatBytes(
          item.receivedBytes,
        );
        final totalText = item.totalBytes > 0
            ? SongDownloadStorage.formatBytes(item.totalBytes)
            : '计算中';
        final speedText = SongDownloadStorage.formatSpeed(
          item.speedBytesPerSec,
        );
        statusSubtitle = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              speedText.isNotEmpty
                  ? '$receivedText / $totalText · $speedText'
                  : '$receivedText / $totalText',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const Gap(AppSpacing.xs),
            M3ELinearProgressIndicator(
              value: item.progress,
              backgroundColor: cs.surfaceContainerHighest,
            ),
          ],
        );
      case DownloadTaskStatus.paused:
        final receivedText = SongDownloadStorage.formatBytes(
          item.receivedBytes,
        );
        final totalText = item.totalBytes > 0
            ? ' / ${SongDownloadStorage.formatBytes(item.totalBytes)}'
            : '';
        statusSubtitle = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '已暂停 · $receivedText$totalText',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            if (item.progress != null) ...[
              const Gap(AppSpacing.xs),
              M3ELinearProgressIndicator(
                value: item.progress,
                backgroundColor: cs.surfaceContainerHighest,
                valueColor: AlwaysStoppedAnimation<Color>(
                  cs.onSurfaceVariant.withValues(alpha: 0.45),
                ),
              ),
            ],
          ],
        );
      case DownloadTaskStatus.failed:
        statusSubtitle = Text(
          item.error ?? '下载失败，请重试',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: tt.bodySmall?.copyWith(color: cs.error),
        );
      case DownloadTaskStatus.cancelled:
        statusSubtitle = Text(
          '已取消',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        );
      case DownloadTaskStatus.completed:
        statusSubtitle = const SizedBox.shrink();
    }

    final VoidCallback primaryAction = item.canPause
        ? onPause
        : (item.canResume ? onResume : onRetry);
    final IconData primaryIcon = item.canPause
        ? Icons.pause_rounded
        : (item.canResume ? Icons.play_arrow_rounded : Icons.refresh_rounded);
    final String primaryTooltip = item.canPause
        ? '暂停'
        : (item.canResume ? '继续下载' : '重试');

    final row = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SmartArtworkImage(
            artworkUri: item.song.artworkUri,
            fallbackFilePath: item.song.localPath,
            songId: item.songId,
            size: 48,
            borderRadius: AppRadius.sm,
          ),
          const Gap(AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        item.song.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tt.titleSmall?.copyWith(
                          fontWeight: FontWeight.w500,
                          color: item.isFailed ? cs.error : cs.onSurface,
                        ),
                      ),
                    ),
                    const Gap(AppSpacing.xs),
                    _MetaPill(
                      text: qualityBadge,
                      background: cs.surfaceContainerHighest,
                      foreground: cs.onSurfaceVariant,
                    ),
                  ],
                ),
                const Gap(AppSpacing.xs),
                statusSubtitle,
              ],
            ),
          ),
          const Gap(AppSpacing.xs),
          IconButton(
            tooltip: primaryTooltip,
            icon: Icon(primaryIcon),
            onPressed: primaryAction,
          ),
          IconButton(
            tooltip: item.canCancel ? '取消下载' : '移除记录',
            icon: Icon(Icons.close_rounded, color: cs.onSurfaceVariant),
            onPressed: onCancelOrRemove,
          ),
        ],
      ),
    );

    if (kTvBuild) {
      return DpadFocusable(
        onSelect: primaryAction,
        onLongSelect: onCancelOrRemove,
        child: row,
      );
    }
    return row;
  }
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.text,
    required this.background,
    required this.foreground,
  });

  final String text;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.xsAll,
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: foreground,
          fontWeight: FontWeight.w600,
          fontSize: 10,
        ),
      ),
    );
  }
}

/// Android 手机端纯 `material_ui` 本地目录选择弹层（不引用 DpadFocusable，
/// 确保非 TV 包树摇零 TV 符号，同时返回可直接 `dart:io` 写入的真实路径）。
Future<String?> _showAndroidDirectoryPickerSheet(
  BuildContext context, {
  String? initialPath,
}) {
  return showM3EModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
    builder: (sheetCtx) => _AndroidDirectoryPickerSheet(
      initialPath: initialPath,
    ),
  );
}

class _AndroidDirectoryPickerSheet extends StatefulWidget {
  const _AndroidDirectoryPickerSheet({this.initialPath});

  final String? initialPath;

  @override
  State<_AndroidDirectoryPickerSheet> createState() =>
      _AndroidDirectoryPickerSheetState();
}

class _AndroidDirectoryPickerSheetState
    extends State<_AndroidDirectoryPickerSheet> {
  late String _currentPath;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialPath?.trim() ?? '';
    if (initial.isNotEmpty && Directory(initial).existsSync()) {
      _currentPath = initial;
    } else if (Directory('/storage/emulated/0').existsSync()) {
      _currentPath = '/storage/emulated/0';
    } else {
      _currentPath = '';
    }
  }

  List<Directory> _listVolumes() {
    final volumes = <Directory>[];
    final internal = Directory('/storage/emulated/0');
    if (internal.existsSync()) volumes.add(internal);
    try {
      for (final entity in Directory('/storage').listSync(followLinks: false)) {
        final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (name == 'emulated' || name == 'self' || name == 'adb') continue;
        if (entity is Directory) volumes.add(entity);
      }
    } catch (_) {}
    return volumes;
  }

  List<Directory> _listSubDirs(Directory dir) {
    try {
      return dir
          .listSync(followLinks: false)
          .whereType<Directory>()
          .where((d) {
            final segs = d.uri.pathSegments.where((s) => s.isNotEmpty);
            return segs.isNotEmpty && !segs.last.startsWith('.');
          })
          .toList()
        ..sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
    } catch (_) {
      return const <Directory>[];
    }
  }

  String _baseName(String path) {
    final segs = path.split('/').where((s) => s.isNotEmpty).toList();
    return segs.isEmpty ? path : segs.last;
  }

  void _goUp() {
    if (_currentPath.isEmpty) return;
    if (_currentPath == '/storage/emulated/0') {
      setState(() => _currentPath = '');
      return;
    }
    final parent = Directory(_currentPath).parent.path;
    setState(() => _currentPath = parent == '/storage' ? '' : parent);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final atRoot = _currentPath.isEmpty;
    final entries = atRoot ? _listVolumes() : _listSubDirs(Directory(_currentPath));

    return SafeArea(
      top: false,
      child: Padding(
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
            Text(
              '选择歌曲下载目录',
              style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const Gap(AppSpacing.xs),
            Text(
              atRoot ? '请选择存储位置' : _currentPath,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const Gap(AppSpacing.md),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: atRoot ? null : _goUp,
                  icon: const Icon(Icons.arrow_upward, size: 18),
                  label: const Text('上一级'),
                ),
                const Gap(AppSpacing.sm),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: atRoot
                        ? null
                        : () => Navigator.pop(context, _currentPath),
                    icon: const Icon(Icons.check, size: 18),
                    label: const Text('选择当前文件夹'),
                  ),
                ),
              ],
            ),
            const Gap(AppSpacing.md),
            if (entries.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
                child: Center(
                  child: Text(
                    atRoot ? '未找到可用存储' : '没有子文件夹',
                    style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.45,
                ),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: entries.length,
                  itemBuilder: (context, index) {
                    final dir = entries[index];
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        atRoot
                            ? Icons.sd_storage_outlined
                            : Icons.folder_outlined,
                      ),
                      title: Text(
                        _baseName(dir.path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        dir.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => setState(() => _currentPath = dir.path),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
