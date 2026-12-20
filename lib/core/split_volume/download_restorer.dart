import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import 'volume_naming.dart';
import 'volume_splitter.dart';

/// 下载侧分卷还原协调器。
///
/// 工作流程：
/// 1. 添加下载任务时调用 [tryRegisterPart] 注册分卷
/// 2. 每个分卷下载完成后调用 [onPartDownloaded]
/// 3. 全部到齐后自动还原命名 → 解压 → 交付 → 清理
///
/// 状态按 base+ext 分组，保存在内存中，应用退出后重启仍可继续
/// （由 transfer_manager 持久化的任务状态驱动）。
class DownloadRestorer {
  DownloadRestorer._();

  /// 分卷组状态。
  static final Map<String, _GroupState> _groups = {};

  /// 分卷组 key = base.lower() + '.' + ext.lower()
  static String _groupKey(String base, String ext) =>
      '${base.toLowerCase()}.${ext.toLowerCase()}';

  /// 注册一个分卷下载任务。
  ///
  /// 返回：此任务应保存到的路径（应用缓存目录）。
  /// 返回 null 表示不是分卷文件，走正常下载流程。
  static Future<String?> tryRegisterPart({
    required String fileName,
    required String downloadTargetDir,
  }) async {
    final md = tryMatchDown(fileName);
    if (md == null) return null;

    final key = _groupKey(md.base, md.ext);
    final cacheDir = await _cacheDir();

    _groups.putIfAbsent(key, () => _GroupState(
      base: md.base,
      ext: md.ext,
      total: md.total,
      cacheDir: cacheDir.path,
      targetDir: downloadTargetDir,
    ));

    final state = _groups[key]!;
    state.parts[md.num] = _PartState(
      num: md.num,
      originalName: fileName,
      cachePath: p.join(cacheDir.path, fileName),
    );

    return state.parts[md.num]!.cachePath;
  }

  /// 一个分卷下载完成后调用。
  ///
  /// 返回 null 表示该组尚未到齐，无需额外处理。
  /// 返回非 null 表示已触发还原流程，[result] 含结果信息。
  static Future<DownloadRestoreResult?> onPartDownloaded({
    required String fileName,
  }) async {
    final md = tryMatchDown(fileName);
    if (md == null) return null;

    final key = _groupKey(md.base, md.ext);
    final state = _groups[key];
    if (state == null) return null;

    state.parts[md.num]?.done = true;

    // 检查是否全卷到齐
    if (!state.isComplete) return null;

    AppLog.instance.log('restorer', '${state.base} 全卷到齐，开始还原');

    try {
      return await _restore(state);
    } catch (e) {
      AppLog.instance.log('restorer', '还原失败: ${state.base} $e');
      return DownloadRestoreResult(
        base: state.base,
        success: false,
        error: '$e',
      );
    } finally {
      _groups.remove(key);
    }
  }

  /// 执行还原：改名 → 解压 → 交付 → 清理。
  static Future<DownloadRestoreResult> _restore(_GroupState state) async {
    // 第 1 步：还原命名为 xxx.ext.NNN
    final renameResults = <String>[];
    for (final part in state.parts.values) {
      // part.done must be true by now (already checked in onPartDownloaded)
      final source = File(part.cachePath);
      if (!await source.exists()) {
        throw Exception('分卷文件不存在: ${part.cachePath}');
      }
    }

    // 改名：xxx_part1ofN.7z → xxx.7z.001
    final width = state.total.toString().length > 3
        ? state.total.toString().length
        : 3;
    final renamedPaths = <String>[];
    for (final part in state.parts.values) {
      final num = part.num!;
      final targetName =
          '${state.base}.${state.ext}.${num.toString().padLeft(width, '0')}';
      final targetPath = p.join(state.cacheDir, targetName);
      final source = File(part.cachePath);
      await source.rename(targetPath);
      renamedPaths.add(targetPath);
      renameResults.add(targetName);
    }
    renamedPaths.sort(); // 确保 .001 排第一

    // 第 2 步：7za 解压
    final extractDir = Directory(p.join(state.cacheDir, '_extract_${state.base}'));
    await extractDir.create(recursive: true);

    final firstVolume = renamedPaths.first;
    final extractedPath = await VolumeSplitter.extractFirstVolume(
      archivePath: firstVolume,
      outputDir: extractDir.path,
    );

    if (extractedPath == null) {
      throw Exception('解压后未找到文件');
    }

    final extractedFile = File(extractedPath);

    // 第 3 步：把还原出的文件移到用户目标目录
    final finalPath = p.join(
      state.targetDir,
      p.basename(extractedPath),
    );

    // 处理同名文件：加序号后缀
    String resolvedFinalPath = finalPath;
    var counter = 1;
    while (await File(resolvedFinalPath).exists()) {
      final nameWithoutExt = p.basenameWithoutExtension(finalPath);
      final ext = p.extension(finalPath);
      resolvedFinalPath = p.join(
        state.targetDir,
        '$nameWithoutExt ($counter)$ext',
      );
      counter++;
    }

    final resolvedFile = File(resolvedFinalPath);
    final targetDir = Directory(state.targetDir);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    await extractedFile.copy(resolvedFinalPath);

    // 第 4 步：清理缓存
    for (final path in renamedPaths) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
    try {
      await extractDir.delete(recursive: true);
    } catch (_) {}
    // 清理掉未完成的分卷原文件（如果有残留的 _partNofM）
    for (final part in state.parts.values) {
      try {
        final file = File(part.cachePath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }

    AppLog.instance.log(
      'restorer',
      '${state.base} 还原完成 → $resolvedFinalPath',
    );

    return DownloadRestoreResult(
      base: state.base,
      success: true,
      finalPath: resolvedFinalPath,
    );
  }

  /// 清除指定组的状态（取消或失败时）。
  static void clearGroup(String base, String ext) {
    _groups.remove(_groupKey(base, ext));
  }

  /// 获取分卷下载缓存目录。
  static Future<Directory> _cacheDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'lancloud_volumes'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 测试用：重置所有状态。
  @visibleForTesting
  static void reset() {
    _groups.clear();
  }
}

/// 分卷组状态。
class _GroupState {
  _GroupState({
    required this.base,
    required this.ext,
    required this.total,
    required this.cacheDir,
    required this.targetDir,
  });

  final String base;
  final String ext;
  final int total;
  final String cacheDir;
  final String targetDir;
  final Map<int, _PartState> parts = {};

  bool get isComplete {
    if (parts.length != total) return false;
    return parts.values.every((p) => p.done);
  }
}

class _PartState {
  _PartState({
    required this.num,
    required this.originalName,
    required this.cachePath,
    this.done = false,
  });

  final int num;
  final String originalName;
  final String cachePath;
  bool done;
}

/// 还原结果。
class DownloadRestoreResult {
  const DownloadRestoreResult({
    required this.base,
    required this.success,
    this.finalPath,
    this.error,
  });

  final String base;
  final bool success;
  final String? finalPath;
  final String? error;
}