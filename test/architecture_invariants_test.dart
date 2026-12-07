import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/batch/batch_main.dart';
import 'package:limeimage/core/platform_ops.dart';
import 'package:limeimage/core/utils.dart';
import 'package:limeimage/models/enums.dart';
import 'package:limeimage/models/settings.dart';

List<File> _dartFiles(String dir) =>
    Directory(dir)
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();

String _stripLineComments(String source) => source
    .split('\n')
    .where((line) {
      final t = line.trimLeft();
      return !t.startsWith('//');
    })
    .join('\n');

void main() {
  group('模块隔离与依赖边界', () {
    test('纯 Dart 模块不依赖 dart:ui 或 package:flutter', () {
      final forbidden = RegExp(
        r'''^\s*(import|export)\s+['"](dart:ui|package:flutter/)''',
        multiLine: true,
      );
      final targets = <File>[
        ..._dartFiles('lib/services/decoders'),
        ..._dartFiles('lib/batch/engine'),
        File('tool/decoder_probe.dart'),
        File('tool/pool_check.dart'),
      ];
      expect(targets, isNotEmpty);
      for (final file in targets) {
        final content = file.readAsStringSync();
        expect(
          forbidden.hasMatch(content),
          isFalse,
          reason: '${file.path} 必须保持纯 Dart，禁止引入 dart:ui 或 package:flutter',
        );
      }
    });

    test('lib/models 不反向依赖 services/state/ui/batch', () {
      final reverseDep = RegExp(
        r'''^\s*(import|export)\s+['"](?:\.\./|package:limeimage/)(services|state|ui|batch)/''',
        multiLine: true,
      );
      for (final file in _dartFiles('lib/models')) {
        final content = file.readAsStringSync();
        expect(
          reverseDep.hasMatch(content),
          isFalse,
          reason: '${file.path} 不得反向依赖上层模块',
        );
      }
    });

    test('pubspec.yaml 不引入性能较慢的纯 Dart image 包', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(
        RegExp(r'^\s{2}image\s*:', multiLine: true).hasMatch(pubspec),
        isFalse,
        reason: '解码由 Skia / WIC / lime_native / ffmpeg 负责，不引入 image 包',
      );
    });

    test('tool/ 脚本不调用 stdout.flush()（避免 StreamSink 绑定异常）', () {
      for (final file in _dartFiles('tool')) {
        final code = _stripLineComments(file.readAsStringSync());
        expect(
          code.contains('stdout.flush('),
          isFalse,
          reason: '${file.path} 不应调用 stdout.flush()，请直接使用 print()',
        );
      }
    });

    test('看图与批量转换单实例端口保持分离', () {
      expect(SingleInstance.kViewerPort, 47823);
      expect(kBatchPort, 47824);
      expect(SingleInstance.kViewerPort, isNot(kBatchPort));
    });
  });

  group('CI / Release 流水线与 Windows 打包布局契约', () {
    test('ci.yml 与 release.yml 锁定相同且非空的 FLUTTER_VERSION', () {
      final verRe = RegExp(r'''FLUTTER_VERSION:\s*['"]([^'"]+)['"]''');
      final ci = File('.github/workflows/ci.yml').readAsStringSync();
      final release = File('.github/workflows/release.yml').readAsStringSync();
      final ciVer = verRe.firstMatch(ci)?.group(1);
      final relVer = verRe.firstMatch(release)?.group(1);
      expect(ciVer, isNotNull);
      expect(ciVer, isNotEmpty);
      expect(relVer, ciVer);
    });

    test('Windows 打包脚本编码与相对层级契约', () {
      final batFile = File('packaging/windows/setup.bat');
      final setupPs1 = File('packaging/windows/assoc/setup.ps1');
      final regPs1 = File('packaging/windows/assoc/register-limeimage.ps1');
      expect(batFile.existsSync(), isTrue);
      expect(setupPs1.existsSync(), isTrue);
      expect(regPs1.existsSync(), isTrue);

      final batBytes = batFile.readAsBytesSync();
      expect(
        batBytes.every((b) => b < 0x80),
        isTrue,
        reason: 'setup.bat 必须保持纯 ASCII，避免 cmd 在 chcp 65001 下错位',
      );
      expect(batFile.readAsStringSync(), contains(r'assoc\setup.ps1'));

      for (final ps1 in [setupPs1, regPs1]) {
        final bytes = ps1.readAsBytesSync();
        expect(
          bytes.length >= 3 &&
              bytes[0] == 0xEF &&
              bytes[1] == 0xBB &&
              bytes[2] == 0xBF,
          isTrue,
          reason: '${ps1.path} 必须保留 UTF-8 BOM 以兼容 Windows PowerShell 5.1',
        );
      }
    });

    test('release.yml 与 CMake 安装目标覆盖全部必需产物', () {
      final release = File('.github/workflows/release.yml').readAsStringSync();
      for (final requiredSnippet in const [
        'packaging/windows/setup.bat',
        'packaging/windows/assoc',
        'lime_native.dll',
        'lime_thumb.dll',
        'setup.bat',
        'assoc/setup.ps1',
        'assoc/register-limeimage.ps1',
      ]) {
        expect(
          release,
          contains(requiredSnippet),
          reason: 'release.yml 缺少对 $requiredSnippet 的打包或断言',
        );
      }

      final cmake = File('windows/CMakeLists.txt').readAsStringSync();
      expect(cmake, contains('install(TARGETS lime_thumb'));
      expect(cmake, contains('install(TARGETS lime_native'));
    });
  });

  group('跨语言配置与扩展名一致性', () {
    test('缩略图插件 CLSID 与扩展名在 C++ 与 PowerShell 间一致', () {
      final cpp = File('windows/thumb/thumb_provider.cpp').readAsStringSync();
      final ps1 = File('packaging/windows/assoc/register-limeimage.ps1')
          .readAsStringSync();

      final cppClsid = RegExp(r'kClsidStr\[\]\s*=\s*L"([^"]+)"')
          .firstMatch(cpp)
          ?.group(1);
      final psClsid = RegExp(r"\$thumbClsid\s*=\s*'([^']+)'")
          .firstMatch(ps1)
          ?.group(1);
      expect(cppClsid, isNotNull);
      expect(psClsid, cppClsid);

      final cppCategory = RegExp(r'kThumbHandlerCategory\[\]\s*=\s*L"([^"]+)"')
          .firstMatch(cpp)
          ?.group(1);
      final psCategory = RegExp(r"\$thumbCategory\s*=\s*'([^']+)'")
          .firstMatch(ps1)
          ?.group(1);
      expect(cppCategory, isNotNull);
      expect(psCategory, cppCategory);

      final cppExtBlock = cpp.split('kExtensions[]')[1].split('};')[0];
      final cppExts = RegExp(r'L"(\.[a-z0-9]+)"')
          .allMatches(cppExtBlock)
          .map((m) => m.group(1)!)
          .toSet();
      final psExtLine = ps1.split(r'$thumbExts')[1].split('\n').first;
      final psExts = RegExp(r"'(\.[a-z0-9]+)'")
          .allMatches(psExtLine)
          .map((m) => m.group(1)!)
          .toSet();
      expect(cppExts, isNotEmpty);
      expect(psExts, cppExts);
    });

    test('Windows 文件关联扩展名覆盖全部 kKnownImageExtensions 且批量菜单排除 .cbz', () {
      final ps1 = File('packaging/windows/assoc/register-limeimage.ps1')
          .readAsStringSync();
      final extBlock = ps1.split(r'$Extensions = @(')[1].split('),')[0];
      final psExts = RegExp(r"'(\.[a-z0-9]+)'")
          .allMatches(extBlock)
          .map((m) => m.group(1)!)
          .toSet();

      final missing = kKnownImageExtensions.difference(psExts);
      expect(
        missing,
        isEmpty,
        reason: 'register-limeimage.ps1 缺少扩展名: $missing',
      );
      expect(
        ps1,
        contains(r"$Extensions | Where-Object { $_ -ne '.cbz' }"),
        reason: '批量转换右键菜单必须排除压缩包 .cbz',
      );
    });

    test('C++ 启动引导与 PS1 脚本读取的 settings.json 键均存在于 Settings.toJson()', () {
      final jsonKeys = Settings().toJson().keys.toSet();
      final cpp = File('windows/runner/startup_bootstrap.cpp')
          .readAsStringSync();
      final fnMatch = RegExp(
        r'StartupSettings LoadStartupSettings\(\)\s*\{([\s\S]*?)\n\}',
      ).firstMatch(cpp);
      expect(fnMatch, isNotNull);

      final bootKeys = RegExp(r'key == "([^"]+)"')
          .allMatches(fnMatch!.group(1)!)
          .map((m) => m.group(1)!)
          .toSet();
      expect(bootKeys, isNotEmpty);
      for (final key in bootKeys) {
        expect(
          jsonKeys,
          contains(key),
          reason: 'startup_bootstrap.cpp 读取的键 $key 未在 Settings.toJson() 中导出',
        );
      }
      expect(InstanceMode.reuse.name, 'reuse');
      expect(StartupPlacement.remember.name, 'remember');

      final ps1 = File('packaging/windows/assoc/register-limeimage.ps1')
          .readAsStringSync();
      expect(ps1, contains('.language'));
      expect(jsonKeys, contains('language'));
    });
  });
}
