import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/batch/convert_preset.dart';
import 'package:limeimage/l10n/strings.dart';
import 'package:limeimage/models/enums.dart';
import 'package:limeimage/models/settings.dart';

void main() {
  final fieldDeclRe = RegExp(
    r'^\s+(?:[A-Z][A-Za-z0-9_<>, ?]*|(?:bool|int|double)\??)\s+([a-z][A-Za-z0-9_]*)\s*[=;]',
    multiLine: true,
  );

  group('源码三处同步守卫（字段 / toJson / fromJson）', () {
    test('Settings 字段声明、toJson 与 fromJson 完全对齐', () {
      final src = File('lib/models/settings.dart').readAsStringSync();
      final cls = src.split('class Settings {')[1];
      final header = cls.split('Rect? get savedBounds')[0];
      final toRest = cls.split('Map<String, dynamic> toJson() => {')[1];
      final toPart = toRest.split('};')[0];
      final fromPart = cls.split(
        'static Settings fromJson(Map<String, dynamic> j) {',
      )[1];

      final declared = fieldDeclRe
          .allMatches(header)
          .map((m) => m.group(1)!)
          .toSet();
      final toKeys = RegExp(r"'([a-zA-Z0-9_]+)':")
          .allMatches(toPart)
          .map((m) => m.group(1)!)
          .toSet();
      final fromKeys = RegExp(
        r"(?:\b[dib]\(\s*|j\[\s*|containsKey\(\s*)'([a-zA-Z0-9_]+)'",
      ).allMatches(fromPart).map((m) => m.group(1)!).toSet();

      expect(declared, isNotEmpty);
      expect(
        declared,
        equals(toKeys),
        reason:
            'Settings 字段与 toJson() 不一致: '
            '缺写=${declared.difference(toKeys)}, 多写=${toKeys.difference(declared)}',
      );
      expect(
        toKeys,
        equals(fromKeys),
        reason:
            'Settings toJson() 与 fromJson() 不一致: '
            '漏读=${toKeys.difference(fromKeys)}, 多读=${fromKeys.difference(toKeys)}',
      );
    });

    test('ConvertPreset 字段声明、toJson 与 fromJson 完全对齐', () {
      final src = File('lib/batch/convert_preset.dart').readAsStringSync();
      final cls = src.split('class ConvertPreset {')[1];
      final header = cls.split('ConvertPreset copy()')[0];
      final toRest = cls.split('Map<String, dynamic> toJson() => {')[1];
      final toPart = toRest.split('};')[0];
      final fromPart = cls
          .split('factory ConvertPreset.fromJson')[1]
          .split('String encode()')[0];

      final declared = fieldDeclRe
          .allMatches(header)
          .map((m) => m.group(1)!)
          .toSet();
      final toKeys = RegExp(r"'([a-zA-Z0-9_]+)':")
          .allMatches(toPart)
          .map((m) => m.group(1)!)
          .toSet();
      final fromKeys = RegExp(r"(?:\b[bins]\(\s*|j\[\s*)'([a-zA-Z0-9_]+)'")
          .allMatches(fromPart)
          .map((m) => m.group(1)!)
          .toSet();

      expect(declared, isNotEmpty);
      expect(
        declared,
        equals(toKeys),
        reason:
            'ConvertPreset 字段与 toJson() 不一致: '
            '缺写=${declared.difference(toKeys)}, 多写=${toKeys.difference(declared)}',
      );
      expect(
        toKeys,
        equals(fromKeys),
        reason:
            'ConvertPreset toJson() 与 fromJson() 不一致: '
            '漏读=${toKeys.difference(fromKeys)}, 多读=${fromKeys.difference(toKeys)}',
      );
    });
  });

  group('全字段非默认值往返序列化', () {
    test('Settings 全部字段往返无静默丢失', () {
      final defaults = Settings().toJson();
      final s = Settings()
        ..language = AppLanguage.japanese
        ..startupPlacement = StartupPlacement.remember
        ..defaultWidth = 1440
        ..defaultHeight = 900
        ..savedX = 120
        ..savedY = 80
        ..savedWidth = 1024
        ..savedHeight = 768
        ..savedMaximized = true
        ..alwaysOnTop = true
        ..startFullscreen = true
        ..instanceMode = InstanceMode.newWindow
        ..theme = ThemePref.light
        ..accentColor = 0xFF43A047
        ..background = BackgroundStyle.checker
        ..titleBarAutoHide = false
        ..titleBarHeight = 42
        ..titleBarHideDelayMs = 450
        ..titleBarShowOnlyName = false
        ..cornerRadius = 10
        ..uiFontScale = 1.25
        ..showHud = false
        ..hudDurationMs = 2000
        ..showStatusBar = true
        ..showStatusPanel = true
        ..statusPanelCorner = PanelCorner.topRight
        ..statusPanelOpacity = 0.65
        ..showFilmstrip = true
        ..contextMenuIcons = true
        ..filmstripHeight = 120
        ..autoHideCursorInFullscreen = false
        ..defaultViewMode = ViewMode.originalSize
        ..rememberViewMode = false
        ..interpolation = Interpolation.high
        ..zoomStep = 1.25
        ..minZoom = 0.1
        ..maxZoom = 16
        ..smoothZoom = false
        ..zoomAnimMs = 240
        ..panInertia = false
        ..inertiaFriction = 0.00002
        ..doubleClickAction = DoubleClickAction.toggleZoom
        ..clickPageAnchor = ClickPageAnchor.cursorFollowWindow
        ..wrapAround = false
        ..upscaleSmallImages = true
        ..applyExifOrientation = false
        ..centerSmallImages = false
        ..keyPanStep = 180
        ..readingDirection = ReadingDirection.rtl
        ..doublePageFirstAlone = true
        ..pageGap = 16
        ..comicGap = 12
        ..scrollStep = 200
        ..smoothScroll = false
        ..smoothWheelScroll = false
        ..smoothWheelScrollMs = 220
        ..comicPreload = 5
        ..transition = TransitionType.fade
        ..transitionMs = 300
        ..maxCacheMB = 1024
        ..prefetchCount = 5
        ..maxDecodeDimension = 4096
        ..ffmpegPath = 'C:/tools/ffmpeg.exe'
        ..decodeInIsolate = false
        ..decodeIsolateCount = 2
        ..highQualityDelayMs = 250
        ..animMaxCachedFrames = 200
        ..thumbSize = 180
        ..progressiveQuality = false
        ..sortField = SortField.time
        ..sortAscending = false
        ..naturalSort = false
        ..includeHidden = true
        ..hideUndecodableFiles = true
        ..deleteToTrash = false
        ..confirmDelete = false
        ..watchFolder = false
        ..rememberLastFolder = false
        ..restoreLastImage = true
        ..lastImagePath = 'C:/pics/demo.png'
        ..slideshowIntervalMs = 5000
        ..slideshowRandom = true
        ..slideshowLoop = false
        ..openArchives = false
        ..animAutoPlay = false
        ..animSpeed = 1.5
        ..shortcuts = {
          'nextImage': ['space'],
        }
        ..modeShortcuts = {
          'comic': {
            'nextImage': ['pagedown'],
          },
        };
      s.mouse[ViewMode.autoFit.name] = MouseBindings(
        wheel: WheelAction.zoom,
        ctrlWheel: WheelAction.scrollVertical,
        shiftWheel: WheelAction.scrollHorizontal,
        altWheel: WheelAction.switchImage,
        leftClick: ClickAction.leftRightPage,
        panButton: DragButton.middle,
        invertWheel: true,
      );

      final encoded = s.toJson();
      for (final entry in encoded.entries) {
        expect(
          entry.value,
          isNot(equals(defaults[entry.key])),
          reason: '新增 Settings 字段 ${entry.key} 时请一并加入非默认值往返测试',
        );
      }

      final restored = Settings.fromJson(encoded);
      expect(restored.toJson(), equals(encoded));
      expect(
        restored.mouseFor(ViewMode.autoFit).leftClick,
        ClickAction.leftRightPage,
      );
      expect(
        restored.mouseFor(ViewMode.autoFit).clone().leftClick,
        ClickAction.leftRightPage,
      );
      // 兼容旧版未包含 leftClick 键的配置：回退为 ClickAction.none
      final legacy = MouseBindings.fromJson({
        'wheel': 'zoom',
      }, MouseBindings.defaultsFor(ViewMode.comic));
      expect(legacy.leftClick, ClickAction.none);
      // 兼容旧版未包含 clickPageAnchor 键的配置：回退为方案 A（窗口接住鼠标）
      expect(
        Settings.fromJson({}).clickPageAnchor,
        ClickPageAnchor.windowFollowCursor,
      );
    });

    test('ConvertPreset 全部字段往返无静默丢失', () {
      final defaults = ConvertPreset().toJson();
      final p = ConvertPreset()
        ..autoOrient = false
        ..rotate = RotateBy.cw90
        ..flipH = true
        ..flipV = true
        ..rotateScope = RotateScope.landscape
        ..crop = CropMode.ratio
        ..ratioW = 4
        ..ratioH = 3
        ..ratioFollowOrientation = false
        ..anchor = 8
        ..marginTop = 10
        ..marginRight = 20
        ..marginBottom = 30
        ..marginLeft = 40
        ..marginUnit = MarginUnit.percent
        ..fixedW = 1280
        ..fixedH = 720
        ..trimTolerance = 24
        ..trimPadding = 8
        ..cropAlign = 16
        ..resize = ResizeMode.longEdge
        ..resizeValue = 1600
        ..fitW = 1024
        ..fitH = 768
        ..megapixels = 2.5
        ..resizeAlign = 32
        ..noUpscale = false
        ..filter = ResizeFilter.nearest
        ..format = OutputFormat.webp
        ..jpegQuality = 75
        ..jpegSubsampling = JpegSubsampling.s444
        ..webpQuality = 90
        ..webpLossless = true
        ..webpEffort = 6
        ..avifQuality = 50
        ..avifSpeed = 4
        ..tiffCompression = TiffCompression.zip
        ..limitSize = true
        ..maxKb = 320
        ..background = 0xFF112233
        ..animated = AnimatedPolicy.skip
        ..keepIfLarger = true
        ..place = OutputPlace.custom
        ..subfolder = 'out'
        ..customDir = 'C:/out'
        ..keepStructure = false
        ..conflict = ConflictPolicy.overwrite
        ..afterRun = AfterRun.openFolder
        ..nameTemplate = '{name}_{seq}'
        ..seqStart = 10
        ..seqDigits = 4
        ..jpegLongExt = true
        ..metadata = MetadataPolicy.stripGps
        ..keepTimestamps = false;

      final encoded = p.toJson();
      for (final entry in encoded.entries) {
        expect(
          entry.value,
          isNot(equals(defaults[entry.key])),
          reason: '新增 ConvertPreset 字段 ${entry.key} 时请一并加入非默认值往返测试',
        );
      }

      final restored = ConvertPreset.fromJson(encoded);
      expect(restored.toJson(), equals(encoded));
      expect(restored, equals(p));
    });
  });
}
