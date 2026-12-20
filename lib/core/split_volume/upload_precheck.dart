import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import '../upload_policy.dart';
import 'volume_naming.dart';
import 'volume_splitter.dart';

/// 分卷目标大小：95 MiB，为网盘单文件限制留出余量。
const int kSplitVolumeBytes = 95 * 1024 * 1024;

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

  bool isOverLimit(int maxBytes) => size > maxBytes;
}

/// 上传前检测的结果。
class UploadPrecheckResult {
  const UploadPrecheckResult({
    this.normalFiles = const [],
    this.splitGroups = const [],
    this.volumeCachePaths = const [],
    this.oversizedCount = 0,
    this.cancelled = false,
    this.errors = const [],
  });

  final List<UploadCandidate> normalFiles;

  /// 每组是一套已改名的分卷：(本地缓存路径, 网盘文件名)。
  final List<List<({String cachePath, String uploadName})>> splitGroups;

  /// 所有已产出的分卷路径，供统计或诊断。
  final List<String> volumeCachePaths;

  final int oversizedCount;
  final bool cancelled;

  /// 分卷失败或不支持时的用户可读错误。
  final List<String> errors;

  bool get hasOversized => oversizedCount > 0;
  bool get hasErrors => errors.isNotEmpty;
}

/// 上传前检测服务：拦截超大文件，执行分卷→改名，返回可直接入队的文件列表。
class UploadPrecheck {
  UploadPrecheck._();

  static int _jobSequence = 0;

  static Future<bool> ensureSplitterAvailable() async =>
      await VolumeSplitter.initialize() != null;

  static Future<Directory> _uploadsRoot() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'lancloud_volumes', 'uploads'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 路径是否是本应用为分卷上传创建的缓存文件（只有这些路径允许自动清理）。
  static Future<bool> isOwnedUploadVolume(String path) async {
    if (path.isEmpty) return false;
    try {
      final tmp = await getTemporaryDirectory();
      final root = p.normalize(p.join(tmp.path, 'lancloud_volumes', 'uploads'));
      final target = p.normalize(p.absolute(path));
      return p.isWithin(root, target);
    } catch (_) {
      return false;
    }
  }

  /// 分析文件列表，分离正常文件与超限文件，并对超限文件分卷、改名。
  ///
  /// [onConfirmation] 返回 true 才继续；用户取消时 [UploadPrecheckResult.cancelled]
  /// 为 true，此时正常文件也暂不入队。
  static Future<UploadPrecheckResult> process({
    required List<UploadCandidate> files,
    required LanzouUploadPolicy policy,
    Future<bool> Function(int oversizedCount)? onConfirmation,
    int? volumeSizeOverride,
    String? cacheRootOverride,
    String? splitterExecutableOverride,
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
    if (oversized.isEmpty) return UploadPrecheckResult(normalFiles: normal);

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

    final binary = await VolumeSplitter.initialize(
      executableOverride: splitterExecutableOverride,
    );
    if (binary == null) {
      AppLog.instance.log('precheck', '7-Zip 不可用，拒绝静默丢弃超限文件');
      return UploadPrecheckResult(
        normalFiles: normal,
        oversizedCount: oversized.length,
        errors: const ['未找到内置 7-Zip，无法分卷上传超过限制的文件'],
      );
    }

    final volumeBytes = volumeSizeOverride ?? kSplitVolumeBytes;
    final root = cacheRootOverride != null
        ? Directory(cacheRootOverride)
        : await _uploadsRoot();
    if (!await root.exists()) await root.create(recursive: true);

    final splitGroups = <List<({String cachePath, String uploadName})>>[];
    final allVolumePaths = <String>[];
    final errors = <String>[];

    for (final file in oversized) {
      final jobId =
          '${DateTime.now().microsecondsSinceEpoch}_${_jobSequence++}';
      final jobDir = Directory(p.join(root.path, 'upload_$jobId'));
      try {
        final rawVolumes = await VolumeSplitter.split(
          sourcePath: file.path,
          outputDir: jobDir.path,
          volumeSizeBytes: volumeBytes,
        );
        final rawNames = rawVolumes.map((vp) => p.basename(vp)).toList();
        final naming = analyzeVolumeNames(rawNames);
        if (naming.hasErrors || naming.analyses.length != 1) {
          throw VolumeSplitException(naming.errors.join('；'));
        }
        final plan = naming.analyses.first;
        if (plan is! UpAnalysis) {
          throw const VolumeSplitException('分卷名称无法识别为上传格式');
        }

        final group = <({String cachePath, String uploadName})>[];
        for (final rename in plan.plans) {
          final cacheFile = File(p.join(jobDir.path, rename.original));
          if (!await cacheFile.exists()) {
            throw VolumeSplitException('缺少分卷：${rename.original}');
          }
          final target = File(p.join(jobDir.path, rename.target));
          if (await target.exists()) await target.delete();
          await cacheFile.rename(target.path);
          group.add((cachePath: target.path, uploadName: rename.target));
        }
        splitGroups.add(group);
        allVolumePaths.addAll(group.map((g) => g.cachePath));
        AppLog.instance.log('precheck', '${file.name} 已分为 ${group.length} 卷');
      } catch (e, st) {
        AppLog.instance.log('precheck', '分卷失败：${file.name} $e\n$st');
        errors.add('${file.name}：$e');
        try {
          if (await jobDir.exists()) await jobDir.delete(recursive: true);
        } catch (_) {}
      }
    }

    return UploadPrecheckResult(
      normalFiles: normal,
      splitGroups: splitGroups,
      volumeCachePaths: allVolumePaths,
      oversizedCount: oversized.length,
      errors: errors,
    );
  }

  /// 清理指定分卷缓存文件。
  static Future<void> cleanupVolumes(List<String> paths) =>
      VolumeSplitter.cleanupVolumes(paths);
}
