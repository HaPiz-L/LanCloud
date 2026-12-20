import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lancloud/core/split_volume/download_restorer.dart';
import 'package:lancloud/core/split_volume/upload_precheck.dart';
import 'package:lancloud/core/split_volume/volume_naming.dart';
import 'package:lancloud/core/split_volume/volume_splitter.dart';
import 'package:lancloud/core/upload_policy.dart';
import 'package:path/path.dart' as p;

Future<File> _writeTestFile(Directory dir, String name, int length) async {
  final random = Random(20261221);
  final sink = File(p.join(dir.path, name)).openWrite();
  const chunk = 64 * 1024;
  var remaining = length;
  while (remaining > 0) {
    final count = min(chunk, remaining);
    sink.add(List<int>.generate(count, (_) => random.nextInt(256)));
    remaining -= count;
  }
  await sink.close();
  return File(p.join(dir.path, name));
}

void main() {
  final isWindows = Platform.isWindows;
  final binary = p.join(
    Directory.current.path,
    'windows',
    'runner',
    'resources',
    '7za.exe',
  );

  group('7za 分卷与自动还原（真实 7za.exe）', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('lancloud_split_test_');
      VolumeSplitter.reset();
      DownloadRestorer.reset();
      final binaryFile = File(binary);
      expect(await binaryFile.exists(), isTrue, reason: '缺少 $binary');
      expect(
        await VolumeSplitter.initialize(executableOverride: binary),
        binary,
      );
    });

    tearDown(() async {
      VolumeSplitter.reset();
      DownloadRestorer.reset();
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });

    test('分卷→改名→各卷写入下载缓存→到齐解压→原文件字节一致', () async {
      final sourceDir = Directory(p.join(temp.path, 'source'))..createSync();
      final fileName = 'LanCloud 分卷验证.v1.bin';
      final bytes = List<int>.of(
        await (await _writeTestFile(
          sourceDir,
          fileName,
          2 * 1024 * 1024 + 34567,
        )).readAsBytes(),
      );
      final uploadDir = Directory(p.join(temp.path, 'upload'))..createSync();
      const volumeBytes = 700 * 1024;
      final raw = await VolumeSplitter.split(
        sourcePath: p.join(sourceDir.path, fileName),
        outputDir: uploadDir.path,
        volumeSizeBytes: volumeBytes,
      );
      expect(raw.length, greaterThanOrEqualTo(3));
      for (final path in raw) {
        expect(await File(path).length(), greaterThan(0));
        expect(
          await File(path).length(),
          lessThanOrEqualTo(volumeBytes + 4096),
        );
      }

      final analysis = analyzeVolumeNames(raw.map(p.basename).toList());
      expect(analysis.errors, isEmpty);
      final plan = analysis.analyses.single as UpAnalysis;
      expect(plan.plans.length, raw.length);
      for (final rename in plan.plans) {
        await File(p.join(uploadDir.path, rename.original))
            .rename(p.join(uploadDir.path, rename.target));
      }

      final targetDir = Directory(p.join(temp.path, 'delivered'))..createSync();
      final cacheRoot = Directory(p.join(temp.path, 'download-cache'))
        ..createSync();
      DownloadRestoreResult? finalResult;
      for (var i = 0; i < plan.plans.length; i++) {
        final part = plan.plans[i];
        final num = i + 1;
        final ticket = await DownloadRestorer.reservePart(
          taskId: 'download_$num',
          fileName: part.target,
          targetDir: targetDir.path,
          accountUid: 'test-user',
          folderId: 'test-folder',
          cacheRootOverride: cacheRoot.path,
        );
        expect(ticket, isNotNull);
        await File(p.join(uploadDir.path, part.target)).copy(ticket!.cachePath);
        final result = await DownloadRestorer.onPartDownloaded(ticket);
        if (num < plan.plans.length) {
          expect(result, isNull, reason: '未到齐时不应提前解压');
          expect(targetDir.listSync(), isEmpty);
        } else {
          finalResult = result;
        }
      }
      expect(finalResult, isNotNull);
      expect(finalResult!.success, isTrue, reason: finalResult.error);
      expect(p.basename(finalResult.finalPath!), fileName);
      final restored = List<int>.of(
        await File(finalResult.finalPath!).readAsBytes(),
      );
      expect(restored.length, bytes.length);
      expect(restored, bytes);
      // 还原成功应清理本次缓存分卷与中间目录。
      final cacheDirs = cacheRoot.existsSync()
          ? cacheRoot.listSync(recursive: true).whereType<Directory>()
          : const <Directory>[];
      expect(
        cacheDirs.where((d) => p.basename(d.path).startsWith('g_')),
        isEmpty,
      );
    });

    test('目标目录已有重名文件时保留两者，不覆盖用户文件', () async {
      final sourceDir = Directory(p.join(temp.path, 'source'))..createSync();
      final file = await _writeTestFile(sourceDir, '同名冲突.bin', 1024 * 1024);
      final bytes = List<int>.of(await file.readAsBytes());
      final uploadDir = Directory(p.join(temp.path, 'upload'))..createSync();
      final raw = await VolumeSplitter.split(
        sourcePath: file.path,
        outputDir: uploadDir.path,
        volumeSizeBytes: 400 * 1024,
      );
      final up =
          analyzeVolumeNames(raw.map(p.basename).toList()).analyses.single
              as UpAnalysis;
      final targetDir = Directory(p.join(temp.path, 'delivered'))..createSync();
      final existing = File(p.join(targetDir.path, p.basename(file.path)));
      await existing.writeAsString('用户原有内容');
      final cacheRoot = Directory(p.join(temp.path, 'cache'))..createSync();
      DownloadRestoreResult? result;
      for (final plan in up.plans) {
        final original = File(p.join(uploadDir.path, plan.original));
        if (await original.exists()) {
          await original.rename(p.join(uploadDir.path, plan.target));
        }
        final num = int.parse(
          RegExp(r'_part(\d+)of').firstMatch(plan.target)!.group(1)!,
        );
        final ticket = await DownloadRestorer.reservePart(
          taskId: 'collision_$num',
          fileName: plan.target,
          targetDir: targetDir.path,
          cacheRootOverride: cacheRoot.path,
        );
        await File(p.join(uploadDir.path, plan.target)).copy(ticket!.cachePath);
        final r = await DownloadRestorer.onPartDownloaded(ticket);
        if (r != null) result = r;
      }
      expect(result?.success, isTrue, reason: result?.error);
      expect(result!.finalPath, isNot(existing.path));
      expect(await existing.readAsString(), '用户原有内容');
      expect(List<int>.of(await File(result.finalPath!).readAsBytes()), bytes);
    });

    test('UploadPrecheck 对超限文件确认后分卷改名，未超限文件原样保留', () async {
      final sourceDir = Directory(p.join(temp.path, 'source'))..createSync();
      final small = await _writeTestFile(sourceDir, '小文件.txt', 200 * 1024);
      final large = await _writeTestFile(sourceDir, '超限样本.bin', 2500 * 1024);
      final largeBytes = List<int>.of(await large.readAsBytes());
      final cacheRoot = Directory(p.join(temp.path, 'upload-cache'))
        ..createSync();
      final policy = LanzouUploadPolicy(
        maxFileBytes: 1024 * 1024,
        allowedExtensions: kFallbackUploadExtensions,
      );
      var confirmCount = 0;
      final result = await UploadPrecheck.process(
        files: [
          UploadCandidate(
            name: '小文件.txt',
            path: small.path,
            size: await small.length(),
          ),
          UploadCandidate(
            name: '超限样本.bin',
            path: large.path,
            size: await large.length(),
          ),
        ],
        policy: policy,
        cacheRootOverride: cacheRoot.path,
        volumeSizeOverride: 700 * 1024,
        splitterExecutableOverride: binary,
        onConfirmation: (count) async {
          confirmCount = count;
          return true;
        },
      );
      expect(confirmCount, 1);
      expect(result.cancelled, isFalse);
      expect(result.errors, isEmpty);
      expect(result.normalFiles.map((f) => f.name), ['小文件.txt']);
      final group = result.splitGroups.single;
      expect(group.length, greaterThanOrEqualTo(3));
      expect(
        group.map((v) => v.uploadName),
        everyElement(matches(RegExp(r'^超限样本_part\d+of\d+\.7z$'))),
      );
      for (final vol in group) {
        final file = File(vol.cachePath);
        expect(await file.exists(), isTrue);
        expect(await file.length(), greaterThan(0));
        expect(await file.length(), lessThanOrEqualTo(policy.maxFileBytes));
      }
      // 还原该组并核对原始大文件内容，证明“改名不改字节”。
      DownloadRestorer.reset();
      final delivered = Directory(p.join(temp.path, 'precheck-delivered'))
        ..createSync();
      DownloadRestoreResult? restored;
      for (final vol in group) {
        final ticket = await DownloadRestorer.reservePart(
          taskId: vol.uploadName,
          fileName: vol.uploadName,
          targetDir: delivered.path,
          cacheRootOverride: p.join(temp.path, 'precheck-download-cache'),
        );
        await File(vol.cachePath).copy(ticket!.cachePath);
        restored = await DownloadRestorer.onPartDownloaded(ticket) ?? restored;
      }
      expect(restored?.success, isTrue, reason: restored?.error);
      expect(
        List<int>.of(await File(restored!.finalPath!).readAsBytes()),
        largeBytes,
      );
    });

    test('用户取消确认时不产出分卷，也不返回待上传文件', () async {
      final sourceDir = Directory(p.join(temp.path, 'source'))..createSync();
      final large = await _writeTestFile(sourceDir, '取消样本.bin', 1200 * 1024);
      final cacheRoot = Directory(p.join(temp.path, 'upload-cache'))
        ..createSync();
      final result = await UploadPrecheck.process(
        files: [
          UploadCandidate(
            name: '取消样本.bin',
            path: large.path,
            size: await large.length(),
          ),
        ],
        policy: LanzouUploadPolicy(
          maxFileBytes: 1024 * 1024,
          allowedExtensions: kFallbackUploadExtensions,
        ),
        cacheRootOverride: cacheRoot.path,
        splitterExecutableOverride: binary,
        onConfirmation: (_) async => false,
      );
      expect(result.cancelled, isTrue);
      expect(result.splitGroups, isEmpty);
      expect(cacheRoot.listSync(), isEmpty);
    });
  }, skip: isWindows ? false : '仅验证 Windows 发布目标');
}
