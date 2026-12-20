import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import '../upload_policy.dart';
import 'volume_naming.dart';
import 'volume_splitter.dart';

/// 待处理的文件候选。
class UploadCandidate {
  const UploadCandidate({
    required this.name,
    required this.path,
    required this.size,
  });

  final String name;
  final String path;
  final int size;

  /// 是否超过指定限制。
  bool isOverLimit(int maxBytes) => size > maxBytes;
}

/// 上传前检测的结果。
///
/// [normalFiles] 可直接走现有上传流程。
/// [splitGroups] 每项是一组分卷文件（已改名、已放到缓存目录），
///  调用方需要把它们逐卷加入上传队列。
/// [oversizedCount] 触发分卷的原文件数量。
/// [cancelled] 用户取消了分卷确认。
class UploadPrecheckResult {
  const UploadPrecheckResult({
    this.normalFiles = const [],
    this.splitGroups = const [],
    this.volumeCachePaths = const [],
    this.oversizedCount = 0,
    this.cancelled = false,
  });

  final List<UploadCandidate> normalFiles;

  /// 每一组是一套分卷，每卷是一个 (本地缓存路径, 网盘文件名)
  final List<List<({String cachePath, String uploadName})>> splitGroups;

  /// 所有分卷缓存文件路径（用于后续清理）。
  final List<String> volumeCachePaths;

  final int oversizedCount;
  final bool cancelled;

  bool get hasOversized => oversizedCount > 0;
}

/// 上传前检测服务：拦截超大文件，执行分卷→改名，返回可直接入队的文件列表。
class UploadPrecheck {
  UploadPrecheck._();

  /// 确保 7za 已初始化。
  static Future<bool> ensureSplitterAvailable() =>
      VolumeSplitter.initialize().then((p) => p != null);

  /// 获取分卷缓存目录。
  static Future<Directory> _volumeCacheDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'lancloud_volumes'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 分析文件列表，分离正常文件与超限文件，对超限文件做分卷处理。
  ///
  /// 调用前应已获取 [policy]（调用方从 transferManager / accountState 取）。
  ///
  /// [onConfirmation] 是可选的确认回调：返回 true 表示用户同意分卷。
  /// 如果未提供或返回 false，超限文件静默跳过。
  static Future<UploadPrecheckResult> process({
    required List<UploadCandidate> files,
    required LanzouUploadPolicy policy,
    Future<bool> Function(int oversizedCount)? onConfirmation,
  }) async {
    final normal = <UploadCandidate>[];
    final oversized = <UploadCandidate>[];

    for (final file in files) {
      if (file.isOverLimit(policy.maxFileBytes)) {
        oversized.add(file);
      } else {
        normal.add(file);
      }
    }

    if (oversized.isEmpty) {
      return UploadPrecheckResult(normalFiles: normal);
    }

    // 确认
    if (onConfirmation != null) {
      final ok = await onConfirmation(oversized.length);
      if (!ok) {
        return UploadPrecheckResult(
          normalFiles: normal,
          oversizedCount: oversized.length,
          cancelled: true,
        );
      }
    }

    // 确保 7za 可用
    final available = await ensureSplitterAvailable();
    if (!available) {
      AppLog.instance.log('precheck', '7-Zip 不可用，超限文件将跳过');
      return UploadPrecheckResult(
        normalFiles: normal,
        oversizedCount: oversized.length,
      );
    }

    final cacheDir = await _volumeCacheDir();
    final splitGroups =
        <List<({String cachePath, String uploadName})>>[];
    final allVolumePaths = <String>[];

    for (final file in oversized) {
      try {
        // 分卷压缩
        final volumePaths = await VolumeSplitter.split(
          sourcePath: file.path,
          outputDir: cacheDir.path,
          volumeSizeBytes: 95 * 1024 * 1024,
        );

        if (volumePaths.isEmpty) {
          AppLog.instance.log(
            'precheck',
            '分卷未产出文件: ${file.name}',
          );
          continue;
        }

        // 改名：xxx.7z.001 → xxx_part1ofN.7z
        final volumeNames = volumePaths.map((vp) => p.basename(vp)).toList();
        final naming = analyzeVolumeNames(volumeNames);

        if (naming.hasErrors || naming.analyses.isEmpty) {
          AppLog.instance.log(
            'precheck',
            '分卷改名失败: ${file.name} ${naming.errors.join("; ")}',
          );
          // 清理已产出的原始分卷
          await VolumeSplitter.cleanupVolumes(volumePaths);
          continue;
        }

        final plan = naming.analyses.first as UpAnalysis;
        final groupVolumes = <({String cachePath, String uploadName})>[];

        for (final rename in plan.plans) {
          final cacheFile = File(p.join(cacheDir.path, rename.original));
          final renamedFile = File(p.join(cacheDir.path, rename.target));

          // 重命名
          if (await cacheFile.exists() && !await renamedFile.exists()) {
            await cacheFile.rename(renamedFile.path);
          }

          groupVolumes.add((
            cachePath: renamedFile.path,
            uploadName: rename.target,
          ));
          allVolumePaths.add(renamedFile.path);
        }

        splitGroups.add(groupVolumes);
        AppLog.instance.log(
          'precheck',
          '${file.name} → ${groupVolumes.length} 卷分卷',
        );
      } catch (e) {
        AppLog.instance.log('precheck', '分卷失败: ${file.name} $e');
        // 继续处理下一个文件，不阻塞
      }
    }

    return UploadPrecheckResult(
      normalFiles: normal,
      splitGroups: splitGroups,
      volumeCachePaths: allVolumePaths,
      oversizedCount: oversized.length,
    );
  }

  /// 清理指定分卷缓存。
  static Future<void> cleanupVolumes(List<String> paths) =>
      VolumeSplitter.cleanupVolumes(paths);
}