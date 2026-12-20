/// 分卷压缩包名称解析与改名/还原逻辑。
///
/// 只做纯计算，不触碰文件系统。
///
/// 规则：
/// - 支持 5 种格式：7z / zip / rar / tar / wim
/// - 上传前：xxx.ext.NNN → xxx_partNofTotal.ext
/// - 下载后：xxx_partNofTotal.ext → xxx.ext.NNN（宽度取 max(3, len(str(total)))）
/// - base 与 ext 按小写分组（大小写不敏感），序号必须从 1 开始连续
library;

const _exts = r'7z|zip|rar|tar|wim';

final _patUp = RegExp(
  r'^(?<b>.+)\.(?<e>'
  '$_exts'
  r')\.(?<n>\d{3,})$',
  caseSensitive: false,
);

final _patDown = RegExp(
  r'^(?<b>.+)_part(?<n>\d+)of(?<t>\d+)\.(?<e>'
  '$_exts'
  r')$',
  caseSensitive: false,
);

/// 一次改名/还原动作。
class VolumeRenamePlan {
  const VolumeRenamePlan({required this.original, required this.target});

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
  const VolumeNamingResult({this.analyses = const [], this.errors = const []});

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

typedef _UpItem = ({String base, String ext, int num, String file});
typedef _DownItem = ({
  String base,
  String ext,
  int num,
  int total,
  String file,
});

/// 分析一组文件名，生成改名/还原计划。
///
/// [fileNames] 是同一目录内所有文件名的列表（不含路径）。
VolumeNamingResult analyzeVolumeNames(List<String> fileNames) {
  final up = <_UpItem>[];
  final down = <_DownItem>[];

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

  if (up.isNotEmpty && down.isNotEmpty) {
    return const VolumeNamingResult(errors: ['文件夹内同时存在两种格式的分卷文件，无法自动判断，请手动检查']);
  }

  if (up.isNotEmpty) return _analyzeUp(up);
  return _analyzeDown(down);
}

String _groupKey(String base, String ext) =>
    '${base.toLowerCase()}\u0000${ext.toLowerCase()}';

bool _isConsecutiveFromOne(List<int> nums) {
  for (var i = 0; i < nums.length; i++) {
    if (nums[i] != i + 1) return false;
  }
  return true;
}

VolumeNamingResult _analyzeUp(List<_UpItem> items) {
  final errors = <String>[];
  final analyses = <VolumeAnalysis>[];
  final groups = <String, List<_UpItem>>{};
  for (final item in items) {
    groups.putIfAbsent(_groupKey(item.base, item.ext), () => []).add(item);
  }

  final sortedKeys = groups.keys.toList()..sort();
  for (final key in sortedKeys) {
    final group = groups[key]!..sort((a, b) => a.num.compareTo(b.num));
    final base = group.first.base;
    if (!_isConsecutiveFromOne(group.map((it) => it.num).toList())) {
      errors.add('[$base] 序号不连续，已跳过');
      continue;
    }
    final total = group.length;
    final plans = <VolumeRenamePlan>[
      for (final it in group)
        VolumeRenamePlan(
          original: it.file,
          target: '${it.base}_part${it.num}of$total.${it.ext.toLowerCase()}',
        ),
    ];
    analyses.add(UpAnalysis(base: base, plans: plans));
  }
  return VolumeNamingResult(analyses: analyses, errors: errors);
}

VolumeNamingResult _analyzeDown(List<_DownItem> items) {
  final errors = <String>[];
  final analyses = <VolumeAnalysis>[];
  final groups = <String, List<_DownItem>>{};
  for (final item in items) {
    groups.putIfAbsent(_groupKey(item.base, item.ext), () => []).add(item);
  }

  final sortedKeys = groups.keys.toList()..sort();
  for (final key in sortedKeys) {
    final group = groups[key]!..sort((a, b) => a.num.compareTo(b.num));
    final base = group.first.base;
    final declared = group.first.total;
    final actual = group.length;

    if (group.any((it) => it.total != declared)) {
      errors.add('[$base] 各分卷声明的总卷数不一致，已跳过');
      continue;
    }
    final contiguous = _isConsecutiveFromOne(
      group.map((it) => it.num).toList(),
    );
    if (!contiguous) {
      errors.add('[$base] 序号不连续，已跳过');
    }
    if (actual != declared) {
      errors.add('警告：$base 声明 $declared 卷，实际只有 $actual 卷，可能缺卷');
    }
    if (!contiguous) {
      continue;
    }

    final width = declared.toString().length > 3
        ? declared.toString().length
        : 3;
    final ext = group.first.ext.toLowerCase();
    final plans = <VolumeRenamePlan>[
      for (final it in group)
        VolumeRenamePlan(
          original: it.file,
          target: '${it.base}.$ext.${it.num.toString().padLeft(width, '0')}',
        ),
    ];
    analyses.add(DownAnalysis(base: base, plans: plans, total: declared));
  }
  return VolumeNamingResult(analyses: analyses, errors: errors);
}
