/// 分卷压缩包名称解析与改名/还原逻辑。
///
/// 只做纯计算，不触碰文件系统。
///
/// 规则与 `7z分卷改名.py` 一致：
/// - 支持 5 种格式：7z / zip / rar / tar / wim
/// - 上传前：xxx.ext.NNN → xxx_partNofTotal.ext
/// - 下载后：xxx_partNofTotal.ext → xxx.ext.NNN（宽度取 max(3, len(str(total)))）
/// - base 按小写分组（大小写不敏感），序号必须从 1 开始连续
library;

const _exts = r'7z|zip|rar|tar|wim';

final _patUp = RegExp(
  r'^(?<b>.+)\.(?<e>' '$_exts' r')\.(?<n>\d{3,})$',
  caseSensitive: false,
);

final _patDown = RegExp(
  r'^(?<b>.+)_part(?<n>\d+)of(?<t>\d+)\.(?<e>' '$_exts' r')$',
  caseSensitive: false,
);

/// 一次改名/还原动作。
class VolumeRenamePlan {
  const VolumeRenamePlan({
    required this.original,
    required this.target,
  });

  final String original;
  final String target;
}

/// 一组分卷的分析结果。
sealed class VolumeAnalysis {}

/// 扫描到原始分卷（xxx.ext.NNN），可以执行改名。
class UpAnalysis extends VolumeAnalysis {
  UpAnalysis({required this.base, required this.plans});
  final String base; // 原始 base 名
  final List<VolumeRenamePlan> plans;
}

/// 扫描到改名后分卷（xxx_partNofTotal.ext），可以执行还原。
class DownAnalysis extends VolumeAnalysis {
  DownAnalysis({required this.base, required this.plans, required this.total});
  final String base;
  final List<VolumeRenamePlan> plans;
  final int total; // 声明的 total
}

/// 命名分析结果。
class VolumeNamingResult {
  const VolumeNamingResult({
    this.analyses = const [],
    this.errors = const [],
  });

  final List<VolumeAnalysis> analyses;
  final List<String> errors;

  bool get hasErrors => errors.isNotEmpty;
  bool get isEmpty => analyses.isEmpty && errors.isEmpty;
}

/// 解析单个文件名，返回匹配信息。
({String base, String ext, int num})? tryMatchUp(String name) {
  final m = _patUp.firstMatch(name);
  if (m == null) return null;
  return (
    base: m.namedGroup('b')!,
    ext: m.namedGroup('e')!,
    num: int.parse(m.namedGroup('n')!),
  );
}

/// 解析单个文件名（改名格式），返回匹配信息。
({String base, String ext, int num, int total})? tryMatchDown(String name) {
  final m = _patDown.firstMatch(name);
  if (m == null) return null;
  return (
    base: m.namedGroup('b')!,
    ext: m.namedGroup('e')!,
    num: int.parse(m.namedGroup('n')!),
    total: int.parse(m.namedGroup('t')!),
  );
}

/// 分析一组文件名，生成改名/还原计划。
///
/// [fileNames] 是同一目录内所有文件名的列表（不含路径）。
VolumeNamingResult analyzeVolumeNames(List<String> fileNames) {
  final up = <({String base, String ext, int num, String file})>[];
  final down = <({String base, String ext, int num, int total, String file})>[];

  for (final name in fileNames) {
    final mu = tryMatchUp(name);
    if (mu != null) {
      up.add((base: mu.base, ext: mu.ext, num: mu.num, file: name));
      continue;
    }
    final md = tryMatchDown(name);
    if (md != null) {
      down.add((
        base: md.base,
        ext: md.ext,
        num: md.num,
        total: md.total,
        file: name,
      ));
    }
  }

  if (up.isEmpty && down.isEmpty) {
    return const VolumeNamingResult();
  }

  final errors = <String>[];
  if (up.isNotEmpty && down.isNotEmpty) {
    errors.add(
      '文件夹内同时存在两种格式的分卷文件，无法自动判断，请手动检查',
    );
    return VolumeNamingResult(errors: errors);
  }

  if (up.isNotEmpty) {
    return _analyzeUp(up);
  }
  return _analyzeDown(down);
}

VolumeNamingResult _analyzeUp(
  List<({String base, String ext, int num, String file})> items,
) {
  return _groupAndProcess(items, (groupItems) {
    final plans = <VolumeRenamePlan>[];
    final total = groupItems.length;
    for (final it in groupItems) {
      final target = '${it.base}_part${it.num}of$total.${it.ext}';
      plans.add(VolumeRenamePlan(original: it.file, target: target));
    }
    return UpAnalysis(base: groupItems.first.base, plans: plans);
  });
}

VolumeNamingResult _analyzeDown(
  List<({String base, String ext, int num, int total, String file})> items,
) {
  return _groupAndProcess(items, (groupItems) {
    final plans = <VolumeRenamePlan>[];
    final declaredTotal = groupItems.first.total;
    final actualCount = groupItems.length;
    final width = declaredTotal.toString().length > 3
        ? declaredTotal.toString().length
        : 3;
    for (final it in groupItems) {
      final target =
          '${it.base}.${it.ext}.${it.num.toString().padLeft(width, '0')}';
      plans.add(VolumeRenamePlan(original: it.file, target: target));
    }
    return DownAnalysis(
      base: groupItems.first.base,
      plans: plans,
      total: declaredTotal,
    );
  }, actualCountWarning: (base, declared, actual) {
    return '警告：$base 声明 $declared 卷，实际只有 $actual 卷，可能缺卷';
  });
}

VolumeNamingResult _groupAndProcess<T, A extends VolumeAnalysis>(
  List<T> items,
  A Function(List<T> groupItems) buildPlan, {
  String Function(String base, int declared, int actual)? actualCountWarning,
}) {
  final errors = <String>[];
  final analyses = <VolumeAnalysis>[];

  // 按小写 base 分组，保留一组内的原始顺序
  final groups = <String, List<T>>{};
  for (final item in items) {
    // items are all variants of ({String base, ...})
    final base = (item as dynamic).base as String;
    groups.putIfAbsent(base.toLowerCase(), () => []).add(item);
  }

  final sortedKeys = groups.keys.toList()..sort();

  for (final key in sortedKeys) {
    var groupItems = groups[key]!;

    // 按 num 排序
    groupItems.sort((a, b) {
      final na = (a as dynamic).num as int;
      final nb = (b as dynamic).num as int;
      return na.compareTo(nb);
    });

    final nums = groupItems.map((it) => (it as dynamic).num as int).toList();
    final total = groupItems.length;
    final expected = List<int>.generate(total, (i) => i + 1);
    if (!_listEquals(nums, expected)) {
      final baseName = (groupItems.first as dynamic).base as String;
      errors.add('[$baseName] 序号不连续，已跳过');
      continue;
    }

    // 还原模式需要检查卷数声明
    if (actualCountWarning != null) {
      final declared = (groupItems.first as dynamic).total as int;
      if (total != declared) {
        errors.add(actualCountWarning(
          (groupItems.first as dynamic).base as String,
          declared,
          total,
        ));
        // 仍然继续处理
      }
    }

    analyses.add(buildPlan(groupItems));
  }

  return VolumeNamingResult(analyses: analyses, errors: errors);
}

bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}