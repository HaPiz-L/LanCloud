import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../app_log.dart';

/// 分卷压缩服务：内嵌 7za.exe 对单文件执行分卷（仅存储，不压缩）。
///
/// 使用方式（典型流程）：
/// - 调用 [initialize] 确保 7za 可用
/// - 调用 [split] 开始分卷；可通过 [FlatSplitProgress] 与 [SplitCanceller] 控制
/// - 成功后主调方执行改名与上传；上传全部完成后调用 [cleanupVolumes]
class VolumeSplitter {
  VolumeSplitter._();

  static String? _cached7zPath;

  /// 确认 7za.exe 可用并缓存路径。
  ///
  /// 按以下顺序查找：
  /// 1. 捆绑的 `7za.exe`（Windows 发布版 `windows/runner/resources/7za.exe`）
  /// 2. PATH 中的 `7za.exe` 或 `7z.exe`
  /// 3. 常见安装路径
  ///
  /// 返回 null 表示找不到。
  static Future<String?> initialize() async {
    if (_cached7zPath != null) return _cached7zPath;

    // 1. 尝试捆绑的 7za.exe
    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final bundled = p.join(exeDir, 'data', 'flutter_assets', '7za.exe');
      if (await File(bundled).exists()) {
        _cached7zPath = bundled;
        AppLog.instance.log('splitter', '使用捆绑的 7za.exe: $bundled');
        return bundled;
      }
    } catch (_) {}

    // 1b. 开发模式下的 resources 目录
    try {
      final devPath = p.join(
        p.dirname(Platform.resolvedExecutable),
        '..',
        '..',
        'windows',
        'runner',
        'resources',
        '7za.exe',
      );
      final dev = File(devPath);
      if (await dev.exists()) {
        _cached7zPath = dev.absolute.path;
        AppLog.instance.log('splitter', '使用开发目录的 7za.exe: $_cached7zPath');
        return _cached7zPath;
      }
    } catch (_) {}

    // 2. 系统 7-Zip
    for (final exeName in ['7za.exe', '7z.exe']) {
      try {
        final result = await Process.run('where', [exeName]);
        if (result.exitCode == 0) {
          final found = (result.stdout as String).trim().split('\n').first.trim();
          if (found.isNotEmpty && await File(found).exists()) {
            _cached7zPath = found;
            AppLog.instance.log('splitter', '使用系统的 $exeName: $found');
            return found;
          }
        }
      } catch (_) {}
    }

    // 3. 常见安装路径
    for (final candidate in [
      r'C:\Program Files\7-Zip\7z.exe',
      r'C:\Program Files (x86)\7-Zip\7z.exe',
    ]) {
      if (await File(candidate).exists()) {
        _cached7zPath = candidate;
        AppLog.instance.log('splitter', '使用安装的 7z.exe: $candidate');
        return candidate;
      }
    }

    AppLog.instance.log('splitter', '未找到 7-Zip');
    return null;
  }

  /// 7za 是否已初始化可用。
  static bool get isAvailable => _cached7zPath != null;

  /// 分卷压缩一个文件。
  ///
  /// [sourcePath] 为原文件的绝对路径；[outputDir] 为临时分卷的输出目录（应用缓存目录）。
  /// 每卷不超过 [volumeSizeBytes] 字节。
  ///
  /// 返回所有分卷文件的完整路径列表（按卷顺序），失败时用 exception 报告。
  ///
  /// [canceller] 可选：外部取消令牌。
  static Future<List<String>> split({
    required String sourcePath,
    required String outputDir,
    int volumeSizeBytes = 95 * 1024 * 1024, // 95 MB
    SplitCanceller? canceller,
  }) async {
    final binary = _cached7zPath;
    if (binary == null) {
      throw Exception('7-Zip 未初始化，请先调用 VolumeSplitter.initialize()');
    }

    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw Exception('源文件不存在: $sourcePath');
    }

    // 确保输出目录存在
    await Directory(outputDir).create(recursive: true);

    final sourceName = p.basenameWithoutExtension(sourcePath);
    final outBase = p.join(outputDir, sourceName);

    // 7z a -t7z -mx0 -v{size}b <outBase>.7z <sourcePath>
    final args = [
      'a',
      '-t7z',
      '-mx0', // 仅存储，不压缩
      '-v${volumeSizeBytes}b',
      '$outBase.7z',
      sourcePath,
    ];

    AppLog.instance.log('splitter', '7z ${args.join(' ')}');

    try {
      final process = await Process.start(
        binary,
        args,
        workingDirectory: outputDir,
        mode: ProcessStartMode.normal,
      );

      // 读取 stderr（7-Zip 把进度输出到 stderr）
      final stderrCompleter = Completer<void>();
      final stderrLines = <String>[];
      process.stderr
          .transform(const SystemEncoding().decoder)
          .transform(const LineSplitter())
          .listen(
        (line) {
          stderrLines.add(line);
          if (canceller?.isCancelled == true) {
            process.kill();
          }
        },
        onDone: () => stderrCompleter.complete(),
        onError: (e) => stderrCompleter.completeError(e),
        cancelOnError: false,
      );

      // 同时消费 stdout
      process.stdout
          .transform(const SystemEncoding().decoder)
          .transform(const LineSplitter())
          .drain();

      final exitCode = await process.exitCode;
      await stderrCompleter.future;

      if (exitCode != 0) {
        final errorText = stderrLines.join('\n');
        throw Exception('7-Zip 分卷失败 (exit $exitCode): $errorText');
      }

      // 收集产出的分卷文件
      final dir = Directory(outputDir);
      final volumes = <FileSystemEntity>[];
      await for (final entity in dir.list()) {
        if (entity is File && p.basename(entity.path).startsWith(sourceName)) {
          volumes.add(entity);
        }
      }

      // 按名称排序
      volumes.sort((a, b) {
        final nameA = p.basename(a.path);
        final nameB = p.basename(b.path);
        return nameA.compareTo(nameB);
      });

      final paths = volumes.map((v) => v.path).toList();
      AppLog.instance.log('splitter', '分卷完成，共 ${paths.length} 卷');
      return paths;
    } catch (e) {
      if (e is Exception) rethrow;
      throw Exception('7-Zip 执行异常: $e');
    }
  }

  /// 解压分卷压缩包（下载侧使用）。
  ///
  /// [archivePath] 为 .7z.001 第一分卷路径；[outputDir] 为解压目标目录。
  static Future<String?> extractFirstVolume({
    required String archivePath,
    required String outputDir,
    SplitCanceller? canceller,
  }) async {
    final binary = _cached7zPath;
    if (binary == null) {
      throw Exception('7-Zip 未初始化');
    }

    await Directory(outputDir).create(recursive: true);

    final args = [
      'x',
      archivePath,
      '-o$outputDir',
      '-y', // 自动覆盖
    ];

    AppLog.instance.log('splitter', '解压: 7z ${args.join(' ')}');

    final process = await Process.start(
      binary,
      args,
      mode: ProcessStartMode.normal,
    );

    // 消费输出防止阻塞
    process.stdout
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .drain();
    final stderrText = await process.stderr
        .transform(const SystemEncoding().decoder)
        .join();

    final exitCode = await process.exitCode;
    if (exitCode != 0) {
      throw Exception('7-Zip 解压失败 (exit $exitCode): $stderrText');
    }

    // 找解压出的文件（排除分卷本身）
    final dir = Directory(outputDir);
    File? extractedFile;
    await for (final entity in dir.list()) {
      if (entity is File &&
          !p.basename(entity.path).contains('.7z.')) {
        extractedFile = entity;
        break;
      }
    }

    AppLog.instance.log('splitter',
      '解压完成: ${extractedFile?.path ?? "未见产出"}');
    return extractedFile?.path;
  }

  /// 删除临时分卷文件。
  static Future<void> cleanupVolumes(List<String> volumePaths) async {
    for (final path in volumePaths) {
      try {
        final file = File(path);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (e) {
        AppLog.instance.log('splitter', '清理分卷失败: $path $e');
      }
    }
  }

  /// 重置 7za 路径缓存（测试用）。
  @visibleForTesting
  static void reset() {
    _cached7zPath = null;
  }
}

/// 分卷压缩进度。
///
/// 当前版本 7za 没有提供精确的字节进度，这个结构用于表示状态变化。
class FlatSplitProgress {
  const FlatSplitProgress(this.event);
  final String event;
}

/// 取消令牌。
class SplitCanceller {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// 临时测试用。正式使用时不手动引入。
@visibleForTesting
void visibleForTestingImportVolumeSplitter() {}