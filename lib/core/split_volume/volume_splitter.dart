import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../app_log.dart';

/// 分卷压缩失败或被取消时抛出的异常。
class VolumeSplitException implements Exception {
  const VolumeSplitException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 分卷压缩服务：调用 7-Zip 命令行版对单文件执行分卷（仅存储，不压缩）。
///
/// 仅支持 Windows 发布版。7za.exe 作为 Flutter 资源随应用打包。
class VolumeSplitter {
  VolumeSplitter._();

  static String? _cached7zPath;

  /// 确认 7za 可用并缓存路径；找不到返回 null。
  ///
  /// [executableOverride] 仅供本地自动化测试指定已校验的 7za.exe。
  static Future<String?> initialize({String? executableOverride}) async {
    if (_cached7zPath != null && await File(_cached7zPath!).exists()) {
      return _cached7zPath;
    }
    _cached7zPath = null;

    if (executableOverride != null && executableOverride.isNotEmpty) {
      final override = File(executableOverride);
      if (await override.exists()) {
        _cached7zPath = override.absolute.path;
        return _cached7zPath;
      }
    }

    // 1. Flutter 资源：data/flutter_assets/<pubspec 中声明的资源路径>。
    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final bundled = p.join(
        exeDir,
        'data',
        'flutter_assets',
        'windows',
        'runner',
        'resources',
        '7za.exe',
      );
      if (await File(bundled).exists()) {
        _cached7zPath = bundled;
        AppLog.instance.log('splitter', '使用随应用打包的 7za.exe');
        return _cached7zPath;
      }
    } catch (_) {}

    // 2. PATH 中的 7za.exe / 7z.exe（兼容本地开发机）。
    for (final exeName in ['7za.exe', '7z.exe']) {
      try {
        final result = await Process.run('where', [exeName]);
        if (result.exitCode == 0) {
          final output = '${result.stdout}';
          final found = output
              .split(RegExp(r'\r?\n'))
              .map((line) => line.trim())
              .firstWhere((line) => line.isNotEmpty, orElse: () => '');
          if (found.isNotEmpty && await File(found).exists()) {
            _cached7zPath = found;
            AppLog.instance.log('splitter', '使用系统的 $exeName');
            return _cached7zPath;
          }
        }
      } catch (_) {}
    }

    // 3. 常见安装路径。
    for (final candidate in [
      r'C:\Program Files\7-Zip\7za.exe',
      r'C:\Program Files\7-Zip\7z.exe',
      r'C:\Program Files (x86)\7-Zip\7z.exe',
    ]) {
      if (await File(candidate).exists()) {
        _cached7zPath = candidate;
        AppLog.instance.log('splitter', '使用系统安装的 7-Zip');
        return _cached7zPath;
      }
    }

    AppLog.instance.log('splitter', '未找到可用的 7za.exe');
    return null;
  }

  /// 7za 是否已初始化并可用。
  static bool get isAvailable => _cached7zPath != null;

  /// 分卷压缩一个文件。
  ///
  /// [outputDir] 应由调用方为本次任务分配独立目录；返回的 `.7z.NNN` 路径已按
  /// 卷号排序。失败时抛出 [VolumeSplitException]，并清理本次产生的半成品。
  static Future<List<String>> split({
    required String sourcePath,
    required String outputDir,
    int volumeSizeBytes = 95 * 1024 * 1024,
    SplitCanceller? canceller,
  }) async {
    final binary = _cached7zPath ?? await initialize();
    if (binary == null) {
      throw const VolumeSplitException('未找到可用的 7-Zip，无法分卷');
    }
    if (volumeSizeBytes <= 0) {
      throw const VolumeSplitException('分卷大小必须大于 0');
    }
    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw VolumeSplitException('源文件不存在：$sourcePath');
    }
    if (canceller?.isCancelled ?? false) {
      throw const VolumeSplitException('已取消分卷');
    }

    final dir = Directory(outputDir);
    await dir.create(recursive: true);
    final stem = p.basenameWithoutExtension(sourcePath);
    final archiveBase = p.join(dir.path, '$stem.7z');
    final args = <String>[
      'a',
      '-t7z',
      '-mx0', // 仅存储，不压缩。
      '-bd',
      '-y',
      '-v${volumeSizeBytes}b',
      archiveBase,
      sourcePath,
    ];

    AppLog.instance.log('splitter', '开始分卷：$stem');
    int exitCode;
    String output;
    try {
      final process = await Process.start(
        binary,
        args,
        workingDirectory: dir.path,
        mode: ProcessStartMode.normal,
      );
      final stdoutFuture = process.stdout
          .transform(systemEncoding.decoder)
          .join();
      final stderrFuture = process.stderr
          .transform(systemEncoding.decoder)
          .join();
      Timer? watcher;
      if (canceller != null) {
        watcher = Timer.periodic(const Duration(milliseconds: 150), (_) {
          if (canceller.isCancelled) process.kill();
        });
      }
      try {
        exitCode = await process.exitCode;
        final stdoutText = await stdoutFuture;
        final stderrText = await stderrFuture;
        output = '$stdoutText\n$stderrText';
      } finally {
        watcher?.cancel();
      }
    } catch (e) {
      await _deleteArchiveOutputs(dir, stem);
      throw VolumeSplitException('无法启动 7-Zip：$e');
    }

    if (exitCode != 0) {
      await _deleteArchiveOutputs(dir, stem);
      if (canceller?.isCancelled ?? false) {
        throw const VolumeSplitException('已取消分卷');
      }
      final tail = output
          .trim()
          .split(RegExp(r'\r?\n'))
          .reversed
          .take(8)
          .toList();
      throw VolumeSplitException(
        '7-Zip 分卷失败（退出码 $exitCode）：${tail.reversed.join(' / ')}',
      );
    }

    final pattern = RegExp('^${RegExp.escape(stem)}\\.7z\\.(\\d+)\$');
    final volumes = <({int num, String path})>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      final match = pattern.firstMatch(name);
      if (match != null) {
        volumes.add((num: int.parse(match.group(1)!), path: entity.path));
      }
    }
    volumes.sort((a, b) => a.num.compareTo(b.num));
    if (volumes.isEmpty) {
      await _deleteArchiveOutputs(dir, stem);
      throw const VolumeSplitException('7-Zip 未产出任何分卷');
    }
    final paths = volumes.map((v) => v.path).toList(growable: false);
    AppLog.instance.log('splitter', '分卷完成，共 ${paths.length} 卷');
    return paths;
  }

  static Future<void> _deleteArchiveOutputs(Directory dir, String stem) async {
    try {
      final prefix = '$stem.7z';
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && p.basename(entity.path).startsWith(prefix)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 从第一卷起解压完整分卷组到全新目录，返回解压出的文件路径。
  static Future<String?> extractFirstVolume({
    required String archivePath,
    required String outputDir,
    SplitCanceller? canceller,
  }) async {
    final binary = _cached7zPath ?? await initialize();
    if (binary == null) {
      throw const VolumeSplitException('未找到可用的 7-Zip，无法解压');
    }
    final dir = Directory(outputDir);
    await dir.create(recursive: true);
    final process = await Process.start(binary, [
      'x',
      archivePath,
      '-o${dir.path}',
      '-y',
      '-bd',
    ], mode: ProcessStartMode.normal);
    final stdoutFuture = process.stdout
        .transform(systemEncoding.decoder)
        .join();
    final stderrFuture = process.stderr
        .transform(systemEncoding.decoder)
        .join();
    Timer? watcher;
    if (canceller != null) {
      watcher = Timer.periodic(const Duration(milliseconds: 150), (_) {
        if (canceller.isCancelled) process.kill();
      });
    }
    try {
      final exitCode = await process.exitCode;
      final stdoutText = await stdoutFuture;
      final stderrText = await stderrFuture;
      if (exitCode != 0) {
        if (canceller?.isCancelled ?? false) {
          throw const VolumeSplitException('已取消解压');
        }
        final tail = '$stdoutText\n$stderrText'
            .trim()
            .split(RegExp(r'\r?\n'))
            .reversed
            .take(8)
            .toList();
        throw VolumeSplitException(
          '7-Zip 解压失败（退出码 $exitCode）：${tail.reversed.join(' / ')}',
        );
      }
    } finally {
      watcher?.cancel();
    }

    final extracted = <String>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) extracted.add(entity.path);
    }
    extracted.sort();
    return extracted.isEmpty ? null : extracted.first;
  }

  /// 删除调用方指定的分卷文件。
  static Future<void> cleanupVolumes(List<String> volumePaths) async {
    for (final path in volumePaths) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (e) {
        AppLog.instance.log('splitter', '清理分卷失败：$path $e');
      }
    }
  }

  /// 重置 7za 路径缓存（测试用）。
  static void reset() {
    _cached7zPath = null;
  }
}

/// 取消令牌。
class SplitCanceller {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}
