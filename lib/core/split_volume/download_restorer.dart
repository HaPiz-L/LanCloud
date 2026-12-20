import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import 'volume_naming.dart';
import 'volume_splitter.dart';

/// 一个已预约缓存位置的分卷下载任务。
class SplitPartTicket {
  const SplitPartTicket({
    required this.groupKey,
    required this.taskId,
    required this.fileName,
    required this.num,
    required this.cachePath,
  });

  final String groupKey;
  final String taskId;
  final String fileName;
  final int num;
  final String cachePath;
}

/// 下载侧分卷还原协调器。
///
/// 分卷成员下载时先写入应用临时目录；同组 1..N 全部非空到齐后，恢复
/// `xxx.ext.NNN` 名称、调用 7za 解压，再把原文件交付到用户下载目录。
class DownloadRestorer {
  DownloadRestorer._();

  static final Map<String, _GroupState> _groups = <String, _GroupState>{};

  static String _groupKey({
    required String accountUid,
    required String folderId,
    required String base,
    required String ext,
    required int total,
  }) {
    return '$accountUid\u0000$folderId\u0000${base.toLowerCase()}'
        '\u0000${ext.toLowerCase()}\u0000$total';
  }

  /// 为开始下载的分卷登记组与缓存路径。
  ///
  /// 非分卷文件名返回 null。
  static Future<SplitPartTicket?> reservePart({
    required String taskId,
    required String fileName,
    required String targetDir,
    String accountUid = '',
    String folderId = '',
    String? cacheRootOverride,
  }) async {
    final md = tryMatchDown(fileName);
    if (md == null) return null;

    final key = _groupKey(
      accountUid: accountUid,
      folderId: folderId,
      base: md.base,
      ext: md.ext,
      total: md.total,
    );
    var state = _groups[key];
    if (state == null) {
      final root =
          cacheRootOverride ??
          p.join(
            (await getTemporaryDirectory()).path,
            'lancloud_volumes',
            'downloads',
          );
      final digest = _fnv1a(key).toRadixString(16);
      final safeBase = md.base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final cacheDir = p.join(
        root,
        'g_${safeBase}_${md.ext.toLowerCase()}_${md.total}_$digest',
      );
      state = _GroupState(
        base: md.base,
        ext: md.ext.toLowerCase(),
        total: md.total,
        cacheDir: cacheDir,
        targetDir: targetDir,
      );
      _groups[key] = state;
    }

    final originalName = p.basename(fileName);
    final cachePath = p.join(state.cacheDir, originalName);
    if (!await Directory(state.cacheDir).exists()) {
      await Directory(state.cacheDir).create(recursive: true);
    }
    state.parts[md.num] = _PartState(
      taskId: taskId,
      originalName: originalName,
      cachePath: cachePath,
    );
    return SplitPartTicket(
      groupKey: key,
      taskId: taskId,
      fileName: originalName,
      num: md.num,
      cachePath: cachePath,
    );
  }

  /// 标记一个分卷下载文件已成功写入缓存；到齐时执行还原。
  ///
  /// 未到齐返回 null。到齐但还原失败返回 `success=false` 的结果，且保留
  /// 缓存文件以便诊断或重试。
  static Future<DownloadRestoreResult?> onPartDownloaded(
    SplitPartTicket ticket,
  ) async {
    final state = _groups[ticket.groupKey];
    if (state == null) return null;
    final part = state.parts[ticket.num];
    if (part == null || part.taskId != ticket.taskId) return null;

    final file = File(ticket.cachePath);
    final length = await file.exists() ? await file.length() : 0;
    if (length <= 0) {
      return DownloadRestoreResult(
        base: state.base,
        success: false,
        error: '分卷 ${ticket.fileName} 下载结果为空',
      );
    }
    part.done = true;

    if (state.restoring || !state.isComplete) return null;
    state.restoring = true;
    AppLog.instance.log('restorer', '${state.base} 全卷到齐，开始还原');
    try {
      final result = await _restore(state);
      if (result.success) _groups.remove(ticket.groupKey);
      state.restoring = false;
      return result;
    } catch (e, st) {
      state.restoring = false;
      AppLog.instance.log('restorer', '还原失败：${state.base} $e\n$st');
      return DownloadRestoreResult(
        base: state.base,
        success: false,
        error: '$e',
      );
    }
  }

  static Future<DownloadRestoreResult> _restore(_GroupState state) async {
    for (var num = 1; num <= state.total; num++) {
      final part = state.parts[num];
      if (part == null || !part.done) {
        throw VolumeSplitException('缺少第 $num 卷');
      }
      final source = File(part.cachePath);
      if (!await source.exists() || await source.length() <= 0) {
        throw VolumeSplitException('分卷文件不存在或为空：${part.originalName}');
      }
    }

    final cacheDir = Directory(state.cacheDir);
    final workDir = Directory(p.join(state.cacheDir, 'work'));
    if (await workDir.exists()) await workDir.delete(recursive: true);
    await workDir.create(recursive: true);

    final width = state.total.toString().length > 3
        ? state.total.toString().length
        : 3;
    final movedBack = <String, String>{};
    try {
      // 还原为 7z 能识别的连续卷名。原始下载文件保存在缓存根目录，失败时搬回。
      for (var num = 1; num <= state.total; num++) {
        final part = state.parts[num]!;
        final canonicalName =
            '${state.base}.${state.ext}.${num.toString().padLeft(width, '0')}';
        final canonicalPath = p.join(workDir.path, canonicalName);
        await File(part.cachePath).rename(canonicalPath);
        movedBack[canonicalPath] = part.cachePath;
      }

      final firstVolume = p.join(
        workDir.path,
        '${state.base}.${state.ext}.${1.toString().padLeft(width, '0')}',
      );
      final extractDir = Directory(p.join(workDir.path, 'extracted'));
      final extractedPath = await VolumeSplitter.extractFirstVolume(
        archivePath: firstVolume,
        outputDir: extractDir.path,
      );
      if (extractedPath == null) {
        throw const VolumeSplitException('解压后未找到原文件');
      }

      final targetDir = Directory(state.targetDir);
      if (!await targetDir.exists()) await targetDir.create(recursive: true);
      final restoredName = p.basename(extractedPath);
      final finalPath = await _uniquePath(
        p.join(state.targetDir, restoredName),
      );
      await File(extractedPath).copy(finalPath);

      // 交付完成后再清理整个分卷缓存目录。
      if (await cacheDir.exists()) {
        try {
          await cacheDir.delete(recursive: true);
        } catch (_) {}
      }
      AppLog.instance.log('restorer', '${state.base} 还原完成：$restoredName');
      return DownloadRestoreResult(
        base: state.base,
        success: true,
        finalPath: finalPath,
      );
    } catch (_) {
      // 还原失败不能让卷只留在 work 目录里：搬回原位置供重试。
      for (final entry in movedBack.entries) {
        try {
          final canonical = File(entry.key);
          if (await canonical.exists() && !await File(entry.value).exists()) {
            await canonical.rename(entry.value);
          }
        } catch (_) {}
      }
      try {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  static Future<String> _uniquePath(String desired) async {
    if (!await File(desired).exists()) return desired;
    final dir = p.dirname(desired);
    final ext = p.extension(desired);
    final base = p.basenameWithoutExtension(desired);
    for (var i = 1; ; i++) {
      final candidate = p.join(dir, '$base ($i)$ext');
      if (!await File(candidate).exists()) return candidate;
    }
  }

  static int _fnv1a(String value) {
    var hash = 0x811c9dc5;
    for (final unit in value.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// 丢弃内存中的组状态（不删除磁盘缓存）。
  static void reset() {
    _groups.clear();
  }
}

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
  final Map<int, _PartState> parts = <int, _PartState>{};
  bool restoring = false;

  bool get isComplete {
    if (parts.length != total) return false;
    for (var num = 1; num <= total; num++) {
      if (!(parts[num]?.done ?? false)) return false;
    }
    return true;
  }
}

class _PartState {
  _PartState({
    required this.taskId,
    required this.originalName,
    required this.cachePath,
  });

  final String taskId;
  final String originalName;
  final String cachePath;
  bool done = false;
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
