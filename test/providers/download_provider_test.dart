import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:md3music/core/services/song_download_storage.dart';
import 'package:md3music/data/models/download_record.dart';
import 'package:md3music/data/models/song.dart';
import 'package:md3music/providers/download_provider.dart';
import 'package:md3music/providers/player_provider.dart' show AudioQuality;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;

  Song makeOnlineSong({
    String id = 'hash_abc123',
    String title = '晴天',
    String artist = '周杰伦',
    String album = '叶惠美',
    bool isCloud = false,
  }) {
    return Song(
      id: id,
      title: title,
      artist: artist,
      album: album,
      duration: const Duration(minutes: 4, seconds: 29),
      isOnline: true,
      isCloud: isCloud,
      albumId: 'album_1',
      albumAudioId: 'audio_1',
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempDir = await Directory.systemTemp.createTemp('md3_download_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('SongDownloadStorage', () {
    test('inspectAudioHeader recognizes unencrypted FLAC and MP3 and rejects KGM/VPR/HTML', () {
      final flac = SongDownloadStorage.inspectAudioHeader(
        <int>[0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22],
      );
      expect(flac.isValid, isTrue);
      expect(flac.detectedFormat, 'flac');

      final mp3Id3 = SongDownloadStorage.inspectAudioHeader(
        <int>[0x49, 0x44, 0x33, 0x03, 0x00, 0x00],
      );
      expect(mp3Id3.isValid, isTrue);
      expect(mp3Id3.detectedFormat, 'mp3');

      final mp3Sync = SongDownloadStorage.inspectAudioHeader(
        <int>[0xFF, 0xFB, 0x90, 0x64],
      );
      expect(mp3Sync.isValid, isTrue);
      expect(mp3Sync.detectedFormat, 'mp3');

      final kgm = SongDownloadStorage.inspectAudioHeader(
        <int>[0x7C, 0xD5, 0x32, 0xEB, 0x86, 0x02],
      );
      expect(kgm.isValid, isFalse);

      final vpr = SongDownloadStorage.inspectAudioHeader(
        <int>[0x05, 0x28, 0xBC, 0x96, 0xE9, 0xE4],
      );
      expect(vpr.isValid, isFalse);

      final html = SongDownloadStorage.inspectAudioHeader(
        '<!DOCTYPE html><html>403</html>'.codeUnits,
      );
      expect(html.isValid, isFalse);
    });

    test('buildUniqueTargetFile sanitizes illegal chars and appends quality tag on collision', () async {
      final storage = SongDownloadStorage(
        indexDirProvider: () async => tempDir,
        downloadDirOverride: () async => tempDir,
      );
      final song = makeOnlineSong(title: 'A/B:C*?"<>|', artist: '歌手:1');
      final first = await storage.buildUniqueTargetFile(
        directory: tempDir,
        song: song,
        format: 'mp3',
        effectiveQuality: '128',
      );
      expect(first.path.endsWith('歌手 1 - A B C.mp3'), isTrue);
      await first.writeAsBytes(const <int>[1, 2, 3]);

      final second = await storage.buildUniqueTargetFile(
        directory: tempDir,
        song: song,
        format: 'mp3',
        effectiveQuality: '320',
      );
      expect(second.path.endsWith('歌手 1 - A B C [HQ].mp3'), isTrue);
    });
  });

  group('DownloadProvider', () {
    test('uses user-selected quality independently and persists completed download', () async {
      final requestedQualities = <AudioQuality>[];
      final storage = SongDownloadStorage(
        indexDirProvider: () async => tempDir,
        downloadDirOverride: () async => tempDir,
      );

      final provider = DownloadProvider(
        storage: storage,
        autoInit: false,
        streamResolver: (song, quality) async {
          requestedQualities.add(quality);
          return ResolvedDownloadStream(
            url: 'https://cdn.example.com/${song.id}_${quality.value}.flac',
            actualQuality: quality.value,
            fileSize: 1024,
            extName: 'flac',
            isTrial: false,
          );
        },
        streamRunner: ({
          required SongDownloadItem task,
          required ResolvedDownloadStream stream,
          required File partFile,
          required CancelToken cancelToken,
          required void Function(int, int, double) onProgress,
        }) async {
          onProgress(512, 1024, 512.0);
          final target = await storage.buildUniqueTargetFile(
            directory: tempDir,
            song: task.song,
            format: 'flac',
            effectiveQuality: stream.actualQuality,
          );
          await target.writeAsBytes(
            <int>[0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22],
          );
          return DownloadedFileResult(
            filePath: target.path,
            fileName: target.path.split(Platform.pathSeparator).last,
            format: 'flac',
            sizeBytes: 8,
          );
        },
      );

      await provider.ensureInitialized();
      final song = makeOnlineSong();
      final res = await provider.enqueue(song, quality: AudioQuality.flac);
      expect(res.isStarted, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(requestedQualities, <AudioQuality>[AudioQuality.flac]);
      expect(provider.completedCount, 1);
      final done = provider.completedTasks.first;
      expect(done.requestedQuality, AudioQuality.flac);
      expect(done.actualQuality, 'flac');
      expect(done.format, 'flac');
      expect(File(done.filePath!).existsSync(), isTrue);

      final localSong = done.toLocalPlaybackSong();
      expect(localSong.isOnline, isFalse);
      expect(localSong.localPath, done.filePath);
      expect(localSong.id, song.id);

      // Wait for queued index writes to flush before re-loading from disk.
      await storage.flushPendingSaves();
      final restored = DownloadProvider(storage: storage, autoInit: false);
      await restored.ensureInitialized();
      expect(restored.completedCount, 1);
      expect(restored.completedTasks.first.id, done.id);

      provider.dispose();
      restored.dispose();
    });

    test('rejects 30s VIP trial stream with clear error message', () async {
      final storage = SongDownloadStorage(
        indexDirProvider: () async => tempDir,
        downloadDirOverride: () async => tempDir,
      );
      final provider = DownloadProvider(
        storage: storage,
        autoInit: false,
        streamResolver: (song, quality) async => const ResolvedDownloadStream(
          url: 'https://cdn.example.com/trial.mp3',
          actualQuality: '128',
          fileSize: 120000,
          isTrial: true,
        ),
      );

      await provider.ensureInitialized();
      await provider.enqueue(makeOnlineSong(), quality: AudioQuality.high);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(provider.completedCount, 0);
      expect(provider.failedCount, 1);
      expect(provider.queueTasks.first.error, contains('试听'));
      provider.dispose();
    });

    test('parses /privilege/lite quality_vip and audio_info sizes', () {
      final parsed = DownloadProvider.parsePrivilegeQualities(
        <String, dynamic>{
          'status': 1,
          'data': [
            {
              'audio_info': {'filesize_128': 4194304},
            },
          ],
          'quality_vip': [
            {
              'hash': 'abc',
              'qualities': [
                {
                  'quality': '320',
                  'exists': 1,
                  'obtainable': 1,
                  'need_vip': 0,
                  'size_text': '9.8MB',
                },
                {
                  'quality': 'flac',
                  'exists': 1,
                  'obtainable': 0,
                  'need_vip': 1,
                  'require_vip_type': 'suvip',
                  'size_text': '32.4MB',
                },
              ],
            },
          ],
        },
        'abc',
      );

      expect(parsed[AudioQuality.standard]?.sizeText, '4.0 MB');
      expect(parsed[AudioQuality.high]?.sizeText, '9.8MB');
      expect(parsed[AudioQuality.high]?.badgeLabel, isNull);
      expect(parsed[AudioQuality.flac]?.sizeText, '32.4MB');
      expect(parsed[AudioQuality.flac]?.badgeLabel, '超级VIP');
    });
  });
}
