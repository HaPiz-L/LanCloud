import 'package:flutter_test/flutter_test.dart';
import 'package:lancloud/core/split_volume/volume_naming.dart';

void main() {
  group('analyzeVolumeNames', () {
    // ---------------------------------------------------------- 改名模式（上传侧）

    test('单组 3 卷 .7z 改名', () {
      final result = analyzeVolumeNames([
        'a.7z.001',
        'a.7z.002',
        'a.7z.003',
      ]);
      expect(result.errors, isEmpty);
      expect(result.analyses, hasLength(1));
      final plan = result.analyses.first as UpAnalysis;
      expect(plan.base, 'a');
      expect(plan.plans, hasLength(3));
      expect(plan.plans[0].original, 'a.7z.001');
      expect(plan.plans[0].target, 'a_part1of3.7z');
      expect(plan.plans[1].original, 'a.7z.002');
      expect(plan.plans[1].target, 'a_part2of3.7z');
      expect(plan.plans[2].original, 'a.7z.003');
      expect(plan.plans[2].target, 'a_part3of3.7z');
    });

    test('单组 10 卷补零（宽度为 3）', () {
      final names = List.generate(10, (i) => 'b.7z.${(i + 1).toString().padLeft(3, '0')}');
      final result = analyzeVolumeNames(names);
      expect(result.errors, isEmpty);
      final plan = result.analyses.first as UpAnalysis;
      expect(plan.base, 'b');
      expect(plan.plans, hasLength(10));
      // 第10卷
      expect(plan.plans[9].original, 'b.7z.010');
      expect(plan.plans[9].target, 'b_part10of10.7z');
    });

    test('多组 base 同时改名', () {
      final result = analyzeVolumeNames([
        'a.7z.001',
        'a.7z.002',
        'b.zip.001',
        'b.zip.002',
        'b.zip.003',
      ]);
      expect(result.errors, isEmpty);
      expect(result.analyses, hasLength(2));
      final a = result.analyses[0] as UpAnalysis;
      expect(a.base, 'a');
      expect(a.plans, hasLength(2));
      final b = result.analyses[1] as UpAnalysis;
      expect(b.base, 'b');
      expect(b.plans, hasLength(3));
    });

    test('大小写不敏感分组', () {
      // .7Z 大写应有同等识别能力
      final result = analyzeVolumeNames([
        'A.7Z.001',
        'a.7z.002',
      ]);
      expect(result.errors, isEmpty);
      expect(result.analyses, hasLength(1));
      final plan = result.analyses.first as UpAnalysis;
      expect(plan.base.toLowerCase(), 'a');
    });

    test('5 种格式均能识别 (.7z .zip .rar .tar .wim)', () {
      final result = analyzeVolumeNames([
        'x.7z.001', 'x.7z.002',
        'y.zip.001', 'y.zip.002',
        'z.rar.001', 'z.rar.002',
        'u.tar.001', 'u.tar.002',
        'v.wim.001', 'v.wim.002',
      ]);
      expect(result.errors, isEmpty);
      expect(result.analyses, hasLength(5));
      // 每组的 ext
      final exts = result.analyses.map((a) {
        final up = a as UpAnalysis;
        final target = up.plans.first.target; // xxx_part1of2.EXT
        return target.split('.').last;
      }).toSet();
      expect(exts, {'7z', 'zip', 'rar', 'tar', 'wim'});
    });

    test('序号不连续 → 跳过并报错', () {
      final result = analyzeVolumeNames([
        'a.7z.001',
        'a.7z.003',
        'a.7z.004',
      ]);
      expect(result.errors, isNotEmpty);
      expect(result.errors.first, contains('序号不连续'));
      expect(result.analyses, isEmpty);
    });

    test('序号不从 1 开始 → 报错', () {
      final result = analyzeVolumeNames([
        'a.7z.002',
        'a.7z.003',
      ]);
      expect(result.errors, isNotEmpty);
      expect(result.errors.first, contains('序号不连续'));
      expect(result.analyses, isEmpty);
    });

    // ---------------------------------------------------------- 还原模式（下载侧）

    test('单组 3 卷还原', () {
      final result = analyzeVolumeNames([
        'a_part1of3.7z',
        'a_part2of3.7z',
        'a_part3of3.7z',
      ]);
      expect(result.errors, isEmpty);
      final plan = result.analyses.first as DownAnalysis;
      expect(plan.base, 'a');
      expect(plan.total, 3);
      expect(plan.plans[0].original, 'a_part1of3.7z');
      expect(plan.plans[0].target, 'a.7z.001');
      expect(plan.plans[1].original, 'a_part2of3.7z');
      expect(plan.plans[1].target, 'a.7z.002');
      expect(plan.plans[2].original, 'a_part3of3.7z');
      expect(plan.plans[2].target, 'a.7z.003');
    });

    test('10 卷还原 → 宽度补零为 3', () {
      final names = List.generate(10, (i) => 'c_part${i + 1}of10.7z');
      final result = analyzeVolumeNames(names);
      expect(result.errors, isEmpty);
      final plan = result.analyses.first as DownAnalysis;
      expect(plan.plans[9].original, 'c_part10of10.7z');
      expect(plan.plans[9].target, 'c.7z.010');
    });

    test('Total > 100 → 宽度按 total 位数', () {
      final names = List.generate(120, (i) => 'big_part${i + 1}of120.7z');
      final result = analyzeVolumeNames(names);
      expect(result.errors, isEmpty);
      final plan = result.analyses.first as DownAnalysis;
      // total=120 → 宽度 = 3，因为 len("120")=3, max(3,3)=3
      expect(plan.plans[119].target, 'big.7z.120');
      // 宽度 >= 3
      expect(plan.plans[0].target, 'big.7z.001');
    });

    test('缺卷 → 警告但仍还原', () {
      final result = analyzeVolumeNames([
        'a_part1of5.7z',
        'a_part2of5.7z',
        'a_part5of5.7z',
      ]);
      expect(result.errors.any((e) => e.contains('可能缺卷')), isTrue);
      // 缺卷 -> 序号检查也会失败 (1,2,5 不连续)
      expect(result.errors.any((e) => e.contains('序号不连续')), isTrue);
    });

    test('还原模式序号不连续 → 报错', () {
      final result = analyzeVolumeNames([
        'a_part1of3.7z',
        'a_part3of3.7z',
      ]);
      expect(result.errors, isNotEmpty);
      expect(result.errors.first, contains('序号不连续'));
      expect(result.analyses, isEmpty);
    });

    test('仅 2 卷声明 3 卷，但序号连续 → 警告缺卷但还原', () {
      final result = analyzeVolumeNames([
        'd_part1of3.7z',
        'd_part2of3.7z',
      ]);
      expect(result.errors.any((e) => e.contains('可能缺卷')), isTrue);
      expect(result.analyses, isNotEmpty);
      final plan = result.analyses.first as DownAnalysis;
      expect(plan.total, 3);
      expect(plan.plans, hasLength(2));
    });

    // ---------------------------------------------------------- 边界与错误

    test('两种格式混存 → 报错', () {
      final result = analyzeVolumeNames([
        'a.7z.001',
        'a_part1of1.7z',
      ]);
      expect(result.errors, isNotEmpty);
      expect(result.errors.first, contains('两种格式'));
      expect(result.analyses, isEmpty);
    });

    test('没有分卷文件 → 返回空', () {
      final result = analyzeVolumeNames(['readme.txt', 'notes.md']);
      expect(result.isEmpty, isTrue);
      expect(result.analyses, isEmpty);
      expect(result.errors, isEmpty);
    });

    test('空文件列表 → 返回空', () {
      final result = analyzeVolumeNames([]);
      expect(result.isEmpty, isTrue);
    });

    test('文件名中间含 part 但不符合分卷模式 → 不误判', () {
      // "part" 出现在 base 里但 _part<n>of<t> 必须紧跟 .ext
      final result = analyzeVolumeNames(['my_part_file.zip']);
      expect(result.isEmpty, isTrue);
    });

    // ---------------------------------------------------------- tryMatch 单测

    group('tryMatchUp', () {
      test('标准 .7z.001', () {
        final m = tryMatchUp('foo.7z.001');
        expect(m, isNotNull);
        expect(m!.base, 'foo');
        expect(m.ext, '7z');
        expect(m.num, 1);
      });

      test('按文件名（有多个点）', () {
        final m = tryMatchUp('AI象棋.7z.003');
        expect(m, isNotNull);
        expect(m!.base, 'AI象棋');
        expect(m.ext, '7z');
        expect(m.num, 3);
      });

      test('不匹配 .7z 无分卷后缀', () {
        expect(tryMatchUp('a.7z'), isNull);
      });

      test('不匹配 2 位序号', () {
        expect(tryMatchUp('a.7z.01'), isNull);
      });

      test('.tar.001 大 tar 格式', () {
        final m = tryMatchUp('data.tar.001');
        expect(m, isNotNull);
        expect(m!.ext, 'tar');
      });

      test('.wim.001', () {
        final m = tryMatchUp('image.wim.001');
        expect(m, isNotNull);
        expect(m!.ext, 'wim');
      });
    });

    group('tryMatchDown', () {
      test('标准 _part1of3.7z', () {
        final m = tryMatchDown('foo_part1of3.7z');
        expect(m, isNotNull);
        expect(m!.base, 'foo');
        expect(m.ext, '7z');
        expect(m.num, 1);
        expect(m.total, 3);
      });

      test('10 卷', () {
        final m = tryMatchDown('bar_part10of10.zip');
        expect(m, isNotNull);
        expect(m!.num, 10);
        expect(m.total, 10);
      });

      test('不匹配 part 在 base 内', () {
        expect(tryMatchDown('part_file.zip'), isNull);
      });

      test('缺 total', () {
        expect(tryMatchDown('a_part1of.7z'), isNull);
      });
    });
  });

  group('往返一致性', () {
    /// 模拟完整流程：改名 → 还原 → 结果应回到原始
    test('5 格式 × 3 卷往返', () {
      final exts = ['7z', 'zip', 'rar', 'tar', 'wim'];
      for (final ext in exts) {
        final base = 'test_$ext';
        final original = [
          '$base.$ext.001',
          '$base.$ext.002',
          '$base.$ext.003',
        ];
        // 改名
        final upResult = analyzeVolumeNames(original);
        expect(upResult.errors, isEmpty);
        final renamed = (upResult.analyses.first as UpAnalysis)
            .plans
            .map((p) => p.target)
            .toList();
        // 还原
        final downResult = analyzeVolumeNames(renamed);
        expect(downResult.errors, isEmpty);
        final restored = (downResult.analyses.first as DownAnalysis)
            .plans
            .map((p) => p.target)
            .toList();
        expect(restored, original);
      }
    });

    test('10 卷往返（补零不变）', () {
      final base = 'roundtrip';
      final original = List.generate(
        10,
        (i) => '${base}.7z.${(i + 1).toString().padLeft(3, '0')}',
      );
      final upResult = analyzeVolumeNames(original);
      final renamed = (upResult.analyses.first as UpAnalysis)
          .plans
          .map((p) => p.target)
          .toList();
      final downResult = analyzeVolumeNames(renamed);
      final restored = (downResult.analyses.first as DownAnalysis)
          .plans
          .map((p) => p.target)
          .toList();
      expect(restored, original);
    });
  });
}