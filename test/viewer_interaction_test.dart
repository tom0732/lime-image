import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/platform_ops.dart';
import 'package:limeimage/core/window_fit.dart';
import 'package:limeimage/l10n/strings.dart';
import 'package:limeimage/models/app_action.dart';
import 'package:limeimage/models/enums.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:limeimage/services/settings_service.dart';
import 'package:limeimage/state/viewer_state.dart';
import 'package:limeimage/ui/app.dart';
import 'package:limeimage/ui/comic_view.dart';
import 'package:limeimage/ui/image_canvas.dart';
import 'package:limeimage/ui/theme.dart';
import 'package:limeimage/ui/title_bar.dart';
import 'package:limeimage/ui/viewer_page.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  _TestSettingsService() {
    settings
      ..language = AppLanguage.simplifiedChinese
      ..showHud = false
      ..progressiveQuality = false
      ..panInertia = false
      ..transition = TransitionType.none;
  }

  @override
  final Settings settings = Settings();

  @override
  void update(void Function(Settings s) mutate, {bool notify = true}) {
    mutate(settings);
    if (notify) notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Marks extends Fake implements MarksService {
  @override
  bool isMarked(String path) => false;
}

class _FakeImages extends Fake implements ImageService {
  _FakeImages([this.pages = const {}]);

  final Map<String, DecodedImage> pages;

  @override
  final Set<String> keepAlive = {};

  @override
  void cancelPrefetch() {}

  @override
  void pin(String path) {}

  @override
  DecodedImage? cached(String path, {int? minWidth}) => pages[path];

  @override
  Future<DecodedImage> load(String path, {required int targetWidth}) async =>
      pages[path]!;

  @override
  Future<void> prefetch(Iterable<String> paths, int targetWidth) async {}
}

DecodedImage _makeDecoded(int width, int height) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
  final picture = recorder.endRecording();
  final frame = picture.toImageSync(width, height);
  picture.dispose();
  return DecodedImage(
    path: 'sample.png',
    naturalWidth: width,
    naturalHeight: height,
    decodedWidth: width,
    frames: [AnimFrame(frame, Duration.zero)],
    orientation: 1,
    fileBytes: 1024,
    truncatedFrames: false,
  );
}

void main() {
  const platformChannel = MethodChannel('limeimage/platform');

  setUp(() {
    PlatformOps.resetNativeWindowOpsForTest();
    PlatformOps.forceNativeWindowOpsForTest = true;
    PlatformOps.initChannel();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
    PlatformOps.resetNativeWindowOpsForTest();
  });

  testWidgets('LimeApp and ViewerPage render without canvas background', (
    tester,
  ) async {
    final settingsService = _TestSettingsService();
    settingsService.settings.background = BackgroundStyle.checker;
    final img = _makeDecoded(800, 600);
    final state =
        ViewerState(
            settingsService: settingsService,
            folder: FolderService(settingsService.settings),
            images: _FakeImages(),
            marks: _Marks(),
          )
          ..image = img
          ..viewport = const Size(800, 600);
    addTearDown(() {
      state.dispose();
      settingsService.dispose();
      img.dispose();
    });

    await tester.pumpWidget(LimeApp(state: state));
    await tester.pump();

    final viewerMaterials = find.ancestor(
      of: find.byType(ViewerPage),
      matching: find.byType(Material),
    );
    final viewerMaterial = tester.widget<Material>(viewerMaterials.first);
    expect(viewerMaterial.color, Colors.transparent);

    final checkerPaints = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .where((w) => w.painter is CheckerPainter);
    expect(checkerPaints, isEmpty);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('mode9 switches to originalSize and reports physical 100%', (
    tester,
  ) async {
    final settingsService = _TestSettingsService();
    final img = _makeDecoded(1200, 900);
    final state =
        ViewerState(
            settingsService: settingsService,
            folder: FolderService(settingsService.settings),
            images: _FakeImages(),
            marks: _Marks(),
          )
          ..image = img
          ..devicePixelRatio = 2.0
          ..viewport = const Size(800, 600);
    state.setWindowMetricsForTest(
      workArea: const Rect.fromLTWH(0, 0, 1920, 1040),
      windowBounds: const Rect.fromLTWH(200, 100, 800, 600),
    );
    addTearDown(() {
      state.dispose();
      settingsService.dispose();
      img.dispose();
    });

    await state.invoke(AppAction.mode9);
    await tester.pump();
    expect(state.mode, ViewMode.originalSize);
    expect(state.tr.scale, closeTo(0.5, 1e-9));
    expect(state.displayZoomPercent, 100);
    expect(state.windowBounds?.size, const Size(600, 450));
  });

  testWidgets(
    'ImageCanvas shows hand cursor and drags desktop window when image fits',
    (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            calls.add(call);
            if (call.method == 'beginWindowDrag') return true;
            return null;
          });

      final settingsService = _TestSettingsService();
      final img = _makeDecoded(800, 600);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: FolderService(settingsService.settings),
              images: _FakeImages(),
              marks: _Marks(),
            )
            ..image = img
            ..viewport = const Size(800, 600);
      state.applyFitForMode(allowWindowResize: false);
      addTearDown(() {
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: ImageCanvas(state: state),
          ),
        ),
      );

      MouseCursor currentCursor() {
        final regions = find.descendant(
          of: find.byType(ImageCanvas),
          matching: find.byType(MouseRegion),
        );
        return tester.widget<MouseRegion>(regions.first).cursor;
      }

      final expectedHand = Platform.isWindows
          ? SystemMouseCursors.click
          : SystemMouseCursors.grabbing;

      expect(currentCursor(), MouseCursor.defer);
      expect(state.canPanImageInside, isFalse);

      // 1. 纯点击（不移动超过 2px）不触发桌面拖窗，保留双击能力。
      final tap = await tester.startGesture(
        const Offset(200, 200),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(currentCursor(), expectedHand);
      expect(
        calls.any(
          (c) => c.method == 'setGrabbingCursor' && c.arguments == true,
        ),
        isTrue,
      );
      await tap.up();
      await tester.pump();
      expect(currentCursor(), MouseCursor.defer);
      expect(calls.where((c) => c.method == 'beginWindowDrag'), isEmpty);

      // 2. 按住并移动超过 2px -> 触发原生桌面拖窗，且 PointerCancel 不提前清空手状。
      calls.clear();
      final drag = await tester.startGesture(
        const Offset(200, 200),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await drag.moveBy(const Offset(12, 8));
      await tester.pump();
      expect(calls.where((c) => c.method == 'beginWindowDrag').length, 1);
      expect(state.tr.offset, Offset.zero);

      await drag.cancel();
      await tester.pump();
      expect(currentCursor(), expectedHand);

      // 原生拖窗结束回调恢复默认光标。
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            platformChannel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('windowDragEnded'),
            ),
            (_) {},
          );
      await tester.pump();
      expect(currentCursor(), MouseCursor.defer);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'ImageCanvas pans inside when oversized and allows Alt+left to drag window',
    (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            calls.add(call);
            if (call.method == 'beginWindowDrag') return true;
            return null;
          });

      final settingsService = _TestSettingsService();
      final img = _makeDecoded(1600, 1200);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: FolderService(settingsService.settings),
              images: _FakeImages(),
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = img
            ..viewport = const Size(800, 600);
      state.applyFitForMode(allowWindowResize: false);
      addTearDown(() {
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: ImageCanvas(state: state),
          ),
        ),
      );

      expect(state.canPanImageInside, isTrue);
      final startOffset = state.tr.offset;

      // 普通左键拖动：执行图内平移，不触发拖窗。
      final pan = await tester.startGesture(
        const Offset(300, 300),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await pan.moveBy(const Offset(50, 30));
      await pan.up();
      await tester.pump();
      expect(state.tr.offset, startOffset + const Offset(50, 30));
      expect(calls.where((c) => c.method == 'beginWindowDrag'), isEmpty);

      // 按住 Alt + 左键拖动：在超大图状态下也可移动桌面窗口。
      final beforeAlt = state.tr.offset;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      try {
        final altDrag = await tester.startGesture(
          const Offset(300, 300),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        await altDrag.moveBy(const Offset(20, 15));
        await tester.pump();
        expect(calls.where((c) => c.method == 'beginWindowDrag').length, 1);
        expect(state.tr.offset, beforeAlt);
        await altDrag.up();
        await tester.pump();
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 250));
    },
  );

  testWidgets(
    'EmptyState shows pure black startup background, dark TitleBar, and drags window',
    (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            calls.add(call);
            if (call.method == 'beginWindowDrag') return true;
            return null;
          });

      final settingsService = _TestSettingsService();
      settingsService.settings
        ..theme = ThemePref.light
        ..titleBarAutoHide = true;
      final img = _makeDecoded(800, 600);
      final state = ViewerState(
        settingsService: settingsService,
        folder: FolderService(settingsService.settings),
        images: _FakeImages(),
        marks: _Marks(),
      )..viewport = const Size(800, 600);
      addTearDown(() {
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      await tester.pumpWidget(LimeApp(state: state));
      await tester.pump();

      final emptyBox = tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.byType(EmptyState),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(emptyBox.color, Colors.black);

      final barBefore = tester.widget<TitleBar>(find.byType(TitleBar));
      expect(barBefore.visible, isTrue);
      expect(barBefore.forceDark, isTrue);

      final drag = await tester.startGesture(
        const Offset(300, 300),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await drag.moveBy(const Offset(12, 10));
      await tester.pump();
      expect(calls.where((c) => c.method == 'beginWindowDrag').length, 1);
      await drag.up();
      await tester.pump();

      // 加载图片后立即退出黑底空载态并恢复自动隐藏标题栏。
      state.image = img;
      state.applyFitForMode(allowWindowResize: false);
      await tester.pump();

      expect(find.byType(EmptyState), findsNothing);
      final barAfter = tester.widget<TitleBar>(find.byType(TitleBar));
      expect(barAfter.visible, isFalse);
      expect(barAfter.forceDark, isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets('sub-pixel DPI delta still drags desktop window instead of pan', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, (call) async {
          calls.add(call);
          if (call.method == 'beginWindowDrag') return true;
          return null;
        });

    final settingsService = _TestSettingsService();
    final img = _makeDecoded(801, 601);
    final state =
        ViewerState(
            settingsService: settingsService,
            folder: FolderService(settingsService.settings),
            images: _FakeImages(),
            marks: _Marks(),
          )
          ..image = img
          ..viewport = const Size(800, 600);
    state.tr
      ..scale = 1.0
      ..offset = Offset.zero;
    addTearDown(() {
      state.dispose();
      settingsService.dispose();
      img.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 800,
          height: 600,
          child: ImageCanvas(state: state),
        ),
      ),
    );

    expect(state.canPanImageInside, isFalse);
    final drag = await tester.startGesture(
      const Offset(200, 200),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await drag.moveBy(const Offset(14, 10));
    await tester.pump();
    expect(calls.where((c) => c.method == 'beginWindowDrag').length, 1);
    expect(state.tr.offset, Offset.zero);
    await drag.up();
    await tester.pump();

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets(
    'ImageCanvas smooth wheel & key zoom eases without rebuild and settles window after shrink',
    (tester) async {
      PlatformOps.disableNativeStageForTest = true;
      final settingsService = _TestSettingsService();
      settingsService.settings
        ..smoothZoom = true
        ..zoomAnimMs = 120
        ..zoomStep = 1.15;
      settingsService.settings.mouseFor(ViewMode.originalSize).wheel =
          WheelAction.zoom;
      final img = _makeDecoded(800, 600);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: FolderService(settingsService.settings),
              images: _FakeImages(),
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = img
            ..viewport = const Size(800, 600);
      state.applyFitForMode(allowWindowResize: false);
      addTearDown(() {
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: ImageCanvas(state: state),
          ),
        ),
      );
      await tester.pump();

      var notifyCount = 0;
      state.addListener(() => notifyCount++);

      const focal = Offset(320, 240);
      final initialScale = state.tr.scale;
      final contentBefore = (focal - state.tr.offset) / initialScale;

      // 连滚两格放大：首帧平滑推进，不一步跳到位且不触发整树 notifyListeners
      for (var i = 0; i < 2; i++) {
        await tester.sendEventToBinding(
          const PointerScrollEvent(
            position: focal,
            scrollDelta: Offset(0, -120),
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 16));
      final targetUp = initialScale * 1.15 * 1.15;
      expect(state.tr.scale, greaterThan(initialScale));
      expect(state.tr.scale, lessThan(targetUp));
      expect(notifyCount, 0);

      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(state.tr.scale, closeTo(targetUp, 1e-4));
      final contentAfter = (focal - state.tr.offset) / state.tr.scale;
      expect(contentAfter.dx, closeTo(contentBefore.dx, 0.5));
      expect(contentAfter.dy, closeTo(contentBefore.dy, 0.5));

      // 键盘缩小也走平滑过渡
      await state.invoke(AppAction.zoomOut);
      await tester.pump(const Duration(milliseconds: 16));
      final targetDown = initialScale * 1.15;
      expect(state.tr.scale, lessThan(targetUp));
      expect(state.tr.scale, greaterThan(targetDown));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(state.tr.scale, closeTo(targetDown, 1e-4));

      // 贴图小窗缩小期间透明窗口保持不动，动画收敛且停手防抖后再一次收口贴紧
      state.tr
        ..scale = 1.0
        ..offset = Offset.zero;
      state.setWindowMetricsForTest(
        workArea: const Rect.fromLTWH(0, 0, 1920, 1040),
        windowBounds: const Rect.fromLTWH(560, 220, 800, 600),
      );
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(400, 300),
          scrollDelta: Offset(0, 120),
        ),
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(state.windowBounds, const Rect.fromLTWH(560, 220, 800, 600));
      expect(state.zoomSessionActive, isTrue);
      // 逐帧推进至动画刚收敛，确认缩小期间全程未提前触发缩窗
      var frames = 0;
      while (frames < 24 && (state.tr.scale - 1 / 1.15).abs() > 1e-6) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.windowBounds, const Rect.fromLTWH(560, 220, 800, 600));
        frames++;
      }
      expect(state.tr.scale, closeTo(1 / 1.15, 1e-6));
      // 刚收敛且未满 500ms 防抖时窗口保持不动，避免连续微调一闪一闪
      expect(state.windowBounds, const Rect.fromLTWH(560, 220, 800, 600));
      await tester.pump(const Duration(milliseconds: 220));
      expect(state.windowBounds, const Rect.fromLTWH(560, 220, 800, 600));
      // 500ms 防抖到期后一次静默收口贴紧缩小后的图片
      await tester.pump(const Duration(milliseconds: 320));
      expect(state.windowBounds!.width, lessThan(800));
      expect(state.windowBounds!.height, lessThan(600));
      expect(state.zoomSessionActive, isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'syncViewportBeforeBuild compensates window origin in the same build frame',
    (tester) async {
      PlatformOps.disableNativeStageForTest = true;
      const wmChannel = MethodChannel('window_manager');
      final pendingBounds = <Completer<Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wmChannel, (call) async {
            if (call.method == 'setBounds' ||
                call.method == 'setSize' ||
                call.method == 'setPosition') {
              final c = Completer<Object?>();
              pendingBounds.add(c);
              return c.future;
            }
            if (call.method == 'getBounds') {
              return <String, double>{
                'x': 560,
                'y': 220,
                'width': 800,
                'height': 600,
              };
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wmChannel, null);
      });

      final settingsService = _TestSettingsService();
      final img = _makeDecoded(800, 600);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: FolderService(settingsService.settings),
              images: _FakeImages(),
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = img
            ..viewport = const Size(800, 600);
      state.tr
        ..scale = 1.0
        ..offset = Offset.zero;
      state.setWindowMetricsForTest(
        workArea: const Rect.fromLTWH(0, 0, 1920, 1040),
        windowBounds: const Rect.fromLTWH(560, 220, 800, 600),
      );
      addTearDown(() {
        for (final c in pendingBounds) {
          if (!c.isCompleted) c.complete();
        }
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      final shifted = <Offset>[];
      state.onWindowOriginShifted = shifted.add;

      // 触发放大预扩：一次性扩到 workArea (0, 0, 1920, 1040)
      state.prepareSmoothZoomWindow(const Offset(400, 300), 1.3);
      expect(state.windowBounds, const Rect.fromLTWH(0, 0, 1920, 1040));
      expect(pendingBounds.length, 1);

      // 模拟 Windows SetWindowPos 同步到达 LayoutBuilder，早于 setBounds 返回：
      // 必须在该帧内立即把 tr.offset 与 focal 补偿 (+560, +220)，不闪偏 1 帧。
      state.syncViewportBeforeBuild(const Size(1920, 1040), 1.0);
      expect(state.tr.offset, const Offset(560, 220));
      expect(shifted, [const Offset(560, 220)]);

      // setBounds 异步返回后不得重复累加 originDelta
      pendingBounds.single.complete();
      await tester.pump();
      expect(state.tr.offset, const Offset(560, 220));
      expect(shifted, [const Offset(560, 220)]);
    },
  );

  testWidgets(
    'left-click action works across ImageCanvas and LongStripView without drag/double-tap conflict',
    (tester) async {
      final settingsService = _TestSettingsService();
      settingsService.settings.doubleClickAction = DoubleClickAction.toggleZoom;
      settingsService.settings.mouseFor(ViewMode.autoFit).leftClick =
          ClickAction.leftRightPage;
      settingsService.settings.mouseFor(ViewMode.longStrip).leftClick =
          ClickAction.nextImage;

      final imgA = _makeDecoded(800, 600);
      final imgB = _makeDecoded(800, 600);
      final imgC = _makeDecoded(800, 600);
      final folder = FolderService(settingsService.settings)
        ..entries = [FileEntry('a.png'), FileEntry('b.png'), FileEntry('c.png')]
        ..index = 1;
      final images = _FakeImages({'a.png': imgA, 'b.png': imgB, 'c.png': imgC});
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: folder,
              images: images,
              marks: _Marks(),
            )
            ..mode = ViewMode.autoFit
            ..image = imgB
            ..viewport = const Size(800, 600);
      state.applyFitForMode(allowWindowResize: false);
      addTearDown(() {
        state.dispose();
        folder.dispose();
        settingsService.dispose();
        imgA.dispose();
        imgB.dispose();
        imgC.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: ImageCanvas(state: state),
          ),
        ),
      );
      await tester.pump();

      // 1. 点击右半边 -> 下一张（index 1 -> 2）
      final rightTap = await tester.startGesture(
        const Offset(600, 300),
        kind: PointerDeviceKind.mouse,
      );
      await rightTap.up();
      await tester.pump();
      expect(folder.index, 2);

      // 2. 点击左半边 -> 上一张（index 2 -> 1）
      final leftTap = await tester.startGesture(
        const Offset(200, 300),
        kind: PointerDeviceKind.mouse,
      );
      await leftTap.up();
      await tester.pump();
      expect(folder.index, 1);

      // 3. 拖动超过 4px 不得误触发单击翻页
      final drag = await tester.startGesture(
        const Offset(600, 300),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(18, 0));
      await drag.up();
      await tester.pump();
      expect(folder.index, 1);

      // 4. 快速连点右侧两次（处于双击窗口内）：仅翻页，不误触双击缩放
      final scaleBefore = state.tr.scale;
      for (var i = 0; i < 2; i++) {
        final fastTap = await tester.startGesture(
          const Offset(600, 300),
          kind: PointerDeviceKind.mouse,
        );
        await fastTap.up();
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(state.tr.scale, closeTo(scaleBefore, 1e-6));

      // 5. 切到长图滚动模式：左键单击同样生效（nextImage）
      folder.index = 0;
      state
        ..mode = ViewMode.longStrip
        ..image = imgA;
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: LongStripView(state: state),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final stripTap = await tester.startGesture(
        const Offset(300, 250),
        kind: PointerDeviceKind.mouse,
      );
      await stripTap.up();
      await tester.pumpAndSettle();
      expect(folder.index, 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'clickPageAnchor supports window-follow (Plan A), cursor-snap (Plan C) and none',
    (tester) async {
      PlatformOps.disableNativeStageForTest = true;
      const wmChannel = MethodChannel('window_manager');
      const platformChannel = MethodChannel('limeimage/platform');
      final snapCalls = <Offset>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wmChannel, (call) async {
            if (call.method == 'isMaximized' || call.method == 'isFullScreen') {
              return false;
            }
            if (call.method == 'getBounds') {
              return <String, double>{
                'x': 160,
                'y': 70,
                'width': 1600,
                'height': 900,
              };
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            if (call.method == 'moveCursorToWindowLocal') {
              final args = (call.arguments as Map).cast<String, Object?>();
              snapCalls.add(
                Offset(
                  (args['x']! as num).toDouble(),
                  (args['y']! as num).toDouble(),
                ),
              );
              return true;
            }
            return null;
          });
      PlatformOps.forceNativeWindowOpsForTest = true;
      addTearDown(() {
        PlatformOps.resetNativeWindowOpsForTest();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wmChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformChannel, null);
      });

      final settingsService = _TestSettingsService();
      settingsService.settings
        ..titleBarAutoHide = true
        ..titleBarHeight = 34
        ..clickPageAnchor = ClickPageAnchor.windowFollowCursor;
      settingsService.settings.mouseFor(ViewMode.originalSize).leftClick =
          ClickAction.leftRightPage;

      final imgBig1 = _makeDecoded(1600, 900);
      final imgSmall = _makeDecoded(420, 320);
      final imgBig2 = _makeDecoded(1600, 900);
      final imgFull = _makeDecoded(1920, 1040);
      final folder = FolderService(settingsService.settings)
        ..entries = [
          FileEntry('big1.png'),
          FileEntry('small.png'),
          FileEntry('big2.png'),
          FileEntry('full.png'),
        ]
        ..index = 0;
      final images = _FakeImages({
        'big1.png': imgBig1,
        'small.png': imgSmall,
        'big2.png': imgBig2,
        'full.png': imgFull,
      });
      const workArea = Rect.fromLTWH(0, 0, 1920, 1040);
      const bigBounds = Rect.fromLTWH(160, 70, 1600, 900);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: folder,
              images: images,
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = imgBig1
            ..viewport = bigBounds.size;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: bigBounds,
      );
      addTearDown(() {
        state.dispose();
        folder.dispose();
        settingsService.dispose();
        imgBig1.dispose();
        imgSmall.dispose();
        imgBig2.dispose();
        imgFull.dispose();
      });

      // —— 方案 A：窗口接住鼠标 + 切回大图自动回中 ——
      // 屏幕坐标 (1400, 520) 位于大图右半区
      state.handleLeftClick(const Offset(1240, 450), bigBounds.size);
      await tester.pump();
      await tester.pump();

      expect(folder.index, 1);
      final smallBoundsA = state.windowBounds!;
      expect(smallBoundsA.size, const Size(420, 320));
      expect(1400.0, greaterThan(smallBoundsA.center.dx + 20));
      expect(1400.0, lessThan(smallBoundsA.right - 20));
      expect(snapCalls, isEmpty);

      // 手指不动继续原地点击屏幕 (1400, 520) -> 切回大图并回归原居中位置
      state.handleLeftClick(
        Offset(1400 - smallBoundsA.left, 520 - smallBoundsA.top),
        smallBoundsA.size,
      );
      await tester.pump();
      await tester.pump();

      expect(folder.index, 2);
      expect(state.windowBounds, bigBounds);

      // 原地连点方向锁：在小图偏右侧窗口内点左半边后遇到满屏宽图，
      // 虽物理坐标已落在满屏图中线右侧，原地继续点仍保持上一张方向。
      folder.index = 1;
      state
        ..image = imgSmall
        ..viewport = smallBoundsA.size;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: smallBoundsA,
      );
      // 先点小图左半区（屏幕 x ≈ smallBoundsA.left + 100 > 960）触发上一张到 index 0，
      // 再人工切到满屏图检查原地再点不会误判成下一张
      state.handleLeftClick(const Offset(100, 160), smallBoundsA.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 0);
      final lockedScreenX = smallBoundsA.left + 100;
      expect(lockedScreenX, greaterThan(workArea.center.dx));

      folder.index = 3;
      state
        ..image = imgFull
        ..viewport = workArea.size;
      state.setWindowMetricsForTest(workArea: workArea, windowBounds: workArea);
      state.handleLeftClick(Offset(lockedScreenX, 520), workArea.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 2);

      // 主动移动鼠标超过 12px 后解除方向锁：点右侧恢复下一张
      state.notePointerHover(const Offset(1500, 520));
      state.handleLeftClick(const Offset(1500, 520), bigBounds.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 3);

      // —— 方案 C：窗口居中不动 + 光标吸附到新窗口同侧 ——
      settingsService.settings.clickPageAnchor =
          ClickPageAnchor.cursorFollowWindow;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: bigBounds,
      );
      await state.goToIndex(0);
      await tester.pump();
      await tester.pump();
      snapCalls.clear();

      state.handleLeftClick(const Offset(1240, 450), bigBounds.size);
      await tester.pump();
      await tester.pump();

      expect(folder.index, 1);
      const smallCentered = Rect.fromLTWH(750, 360, 420, 320);
      expect(state.windowBounds, smallCentered);
      expect(snapCalls, hasLength(1));
      expect(snapCalls.single.dx, closeTo(420 - 48, 1e-6));
      expect(snapCalls.single.dy, closeTo(520 - 360, 1e-6));

      // 在吸附后的位置继续原地点击 -> 切回大图时该位置已在右半区安全区内，不再多余跳转
      state.handleLeftClick(snapCalls.single, smallCentered.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 2);
      expect(state.windowBounds, bigBounds);
      expect(snapCalls, hasLength(1));

      // —— 关闭：窗口保持居中，不移动光标 ——
      settingsService.settings.clickPageAnchor = ClickPageAnchor.none;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: bigBounds,
      );
      await state.goToIndex(0);
      await tester.pump();
      await tester.pump();
      state.handleLeftClick(const Offset(1240, 450), bigBounds.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 1);
      expect(state.windowBounds, smallCentered);
      expect(snapCalls, hasLength(1));
    },
  );

  testWidgets(
    'Windows Stage Mode zooms in and out with zero OS setBounds calls and updates hit region',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1040);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const wmChannel = MethodChannel('window_manager');
      final wmBoundsCalls = <MethodCall>[];
      final regionCalls = <Map<String, Object?>>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wmChannel, (call) async {
            if (call.method == 'setBounds' ||
                call.method == 'setSize' ||
                call.method == 'setPosition') {
              wmBoundsCalls.add(call);
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            if (call.method == 'setStageInputRegion') {
              regionCalls.add((call.arguments as Map).cast<String, Object?>());
            }
            return null;
          });
      PlatformOps.forceNativeStageForTest = true;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wmChannel, null);
      });

      final settingsService = _TestSettingsService();
      settingsService.settings
        ..smoothZoom = true
        ..zoomAnimMs = 120
        ..zoomStep = 1.15;
      settingsService.settings.mouseFor(ViewMode.originalSize).wheel =
          WheelAction.zoom;
      final img = _makeDecoded(800, 600);
      const workArea = Rect.fromLTWH(0, 0, 1920, 1040);
      const initialStage = Rect.fromLTWH(560, 220, 800, 600);
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: FolderService(settingsService.settings),
              images: _FakeImages(),
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = img
            ..viewport = initialStage.size;
      state.tr
        ..scale = 1.0
        ..offset = Offset.zero;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: initialStage,
        hostWindowBounds: workArea,
      );
      addTearDown(() {
        state.dispose();
        settingsService.dispose();
        img.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: workArea.width,
            height: workArea.height,
            child: ViewerPage(state: state),
          ),
        ),
      );
      await tester.pump();
      expect(state.isStageMode, isTrue);
      expect(state.stageRectNotifier.value, initialStage);
      expect(wmBoundsCalls, isEmpty);

      var rebuildCount = 0;
      state.addListener(() => rebuildCount++);

      // 1. 滚轮放大两格：开始前、动画中、停手后均 0 次 OS setBounds，动画热路径 0 次整树重建
      const screenFocal = Offset(560 + 320, 220 + 240);
      for (var i = 0; i < 2; i++) {
        await tester.sendEventToBinding(
          const PointerScrollEvent(
            position: screenFocal,
            scrollDelta: Offset(0, -120),
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 16));
      expect(wmBoundsCalls, isEmpty);
      expect(rebuildCount, 0);
      expect(state.windowBounds!.width, greaterThan(initialStage.width));

      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 600));

      expect(wmBoundsCalls, isEmpty);
      final grown = state.windowBounds!;
      expect(grown.width, greaterThan(initialStage.width));
      expect(grown.height, greaterThan(initialStage.height));
      expect(state.stageRectNotifier.value, grown);
      expect(regionCalls, isNotEmpty);
      expect(regionCalls.last['enabled'], isTrue);
      expect(regionCalls.last['captureAll'], isFalse);
      expect((regionCalls.last['width']! as num).toDouble(), grown.width);
      expect((regionCalls.last['height']! as num).toDouble(), grown.height);

      // 2. 快捷键缩小：同样 0 次 OS setBounds、实时收紧虚拟舞台与穿透热区
      await state.invoke(AppAction.zoomOut);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 600));

      expect(wmBoundsCalls, isEmpty);
      final shrunk = state.windowBounds!;
      expect(shrunk.width, lessThan(grown.width));
      expect(shrunk.height, lessThan(grown.height));
      expect(state.stageRectNotifier.value, shrunk);
      expect((regionCalls.last['width']! as num).toDouble(), shrunk.width);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'Windows Stage Mode drags virtual stage, toggles captureAll, and snaps cursor in host coordinates',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1040);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const wmChannel = MethodChannel('window_manager');
      final wmBoundsCalls = <MethodCall>[];
      final regionCalls = <Map<String, Object?>>[];
      final snapCalls = <Offset>[];
      var nativeDragCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wmChannel, (call) async {
            if (call.method == 'setBounds' ||
                call.method == 'setSize' ||
                call.method == 'setPosition') {
              wmBoundsCalls.add(call);
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            if (call.method == 'setStageInputRegion') {
              regionCalls.add((call.arguments as Map).cast<String, Object?>());
            } else if (call.method == 'beginWindowDrag') {
              nativeDragCalls++;
              return true;
            } else if (call.method == 'moveCursorToWindowLocal') {
              final args = (call.arguments as Map).cast<String, Object?>();
              snapCalls.add(
                Offset(
                  (args['x']! as num).toDouble(),
                  (args['y']! as num).toDouble(),
                ),
              );
              return true;
            }
            return null;
          });
      PlatformOps.forceNativeStageForTest = true;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wmChannel, null);
      });

      final settingsService = _TestSettingsService();
      settingsService.settings
        ..titleBarAutoHide = true
        ..titleBarHeight = 34
        ..clickPageAnchor = ClickPageAnchor.cursorFollowWindow;
      settingsService.settings.mouseFor(ViewMode.originalSize).leftClick =
          ClickAction.leftRightPage;

      final imgBig = _makeDecoded(1600, 900);
      final imgSmall = _makeDecoded(420, 320);
      final folder = FolderService(settingsService.settings)
        ..entries = [FileEntry('big.png'), FileEntry('small.png')]
        ..index = 0;
      final images = _FakeImages({'big.png': imgBig, 'small.png': imgSmall});
      const workArea = Rect.fromLTWH(0, 0, 1920, 1040);
      const bigStage = Rect.fromLTWH(160, 70, 1600, 900);

      // 1. 双击图片冷启动待加载首图期间不显示纯黑 EmptyState
      final bootFolder = FolderService(settingsService.settings);
      final booting = ViewerState(
        settingsService: settingsService,
        folder: bootFolder,
        images: _FakeImages(),
        marks: _Marks(),
        initialStageWindow: true,
      );
      addTearDown(() {
        booting.dispose();
        bootFolder.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: workArea.width,
            height: workArea.height,
            child: ViewerPage(state: booting),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(EmptyState), findsNothing);

      // 2. 虚拟舞台拖窗：直接平移 stageRect，不调用原生 beginWindowDrag 或 setBounds
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: folder,
              images: images,
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = imgBig
            ..viewport = bigStage.size;
      state.tr
        ..scale = 1.0
        ..offset = Offset.zero;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: bigStage,
        hostWindowBounds: workArea,
      );
      addTearDown(() {
        state.dispose();
        folder.dispose();
        settingsService.dispose();
        imgBig.dispose();
        imgSmall.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: workArea.width,
            height: workArea.height,
            child: ViewerPage(state: state),
          ),
        ),
      );
      await tester.pump();

      final drag = await tester.startGesture(
        const Offset(500, 400),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(regionCalls.last['captureAll'], isTrue);
      await drag.moveBy(const Offset(40, 25));
      await tester.pump();
      expect(state.windowBounds, bigStage.shift(const Offset(40, 25)));
      expect(nativeDragCalls, 0);
      expect(wmBoundsCalls, isEmpty);
      await drag.up();
      await tester.pump();
      expect(regionCalls.last['captureAll'], isFalse);

      // 3. 右键菜单与对话框打开时强制关闭穿透
      state.setContextMenuOpen(true);
      expect(regionCalls.last['captureAll'], isTrue);
      state.setContextMenuOpen(false);
      expect(regionCalls.last['captureAll'], isFalse);
      state.setDialogOpen(true);
      expect(regionCalls.last['captureAll'], isTrue);
      state.setDialogOpen(false);
      expect(regionCalls.last['captureAll'], isFalse);

      // 4. Stage Mode 下方案 C 光标吸附按 OS 工作区客户区坐标换算
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: bigStage,
        hostWindowBounds: workArea,
      );
      state.handleLeftClick(const Offset(1240, 450), bigStage.size);
      await tester.pump();
      await tester.pump();
      expect(folder.index, 1);
      expect(wmBoundsCalls, isEmpty);
      expect(state.windowBounds, const Rect.fromLTWH(750, 360, 420, 320));
      expect(snapCalls, hasLength(1));
      expect(snapCalls.single.dx, closeTo(750 + 420 - 48, 1e-6));
      expect(snapCalls.single.dy, closeTo(520, 1e-6));

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'Windows Stage Mode drags small, single-axis oversized, and full oversized images beyond workArea',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1040);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const wmChannel = MethodChannel('window_manager');
      final wmBoundsCalls = <MethodCall>[];
      final regionCalls = <Map<String, Object?>>[];
      var nativeDragCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(wmChannel, (call) async {
            if (call.method == 'setBounds' ||
                call.method == 'setSize' ||
                call.method == 'setPosition') {
              wmBoundsCalls.add(call);
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformChannel, (call) async {
            if (call.method == 'setStageInputRegion') {
              regionCalls.add((call.arguments as Map).cast<String, Object?>());
            } else if (call.method == 'beginWindowDrag') {
              nativeDragCalls++;
              return true;
            }
            return null;
          });
      PlatformOps.forceNativeStageForTest = true;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(wmChannel, null);
      });

      final settingsService = _TestSettingsService();
      settingsService.settings.mouseFor(ViewMode.originalSize).leftClick =
          ClickAction.leftRightPage;
      final imgSmall = _makeDecoded(800, 600);
      final imgTall = _makeDecoded(800, 2000);
      final imgWide = _makeDecoded(2500, 600);
      final imgHuge = _makeDecoded(2500, 2000);
      final folder = FolderService(settingsService.settings)
        ..entries = [
          FileEntry('small.png'),
          FileEntry('tall.png'),
          FileEntry('wide.png'),
          FileEntry('huge.png'),
        ]
        ..index = 0;
      final images = _FakeImages({
        'small.png': imgSmall,
        'tall.png': imgTall,
        'wide.png': imgWide,
        'huge.png': imgHuge,
      });
      const workArea = Rect.fromLTWH(0, 0, 1920, 1040);
      const smallStage = Rect.fromLTWH(560, 220, 800, 600);

      final state =
          ViewerState(
              settingsService: settingsService,
              folder: folder,
              images: images,
              marks: _Marks(),
            )
            ..mode = ViewMode.originalSize
            ..image = imgSmall
            ..viewport = smallStage.size;
      state.tr
        ..scale = 1.0
        ..offset = Offset.zero;
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: smallStage,
        hostWindowBounds: workArea,
      );
      addTearDown(() {
        state.dispose();
        folder.dispose();
        settingsService.dispose();
        imgSmall.dispose();
        imgTall.dispose();
        imgWide.dispose();
        imgHuge.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: workArea.width,
            height: workArea.height,
            child: ViewerPage(state: state),
          ),
        ),
      );
      await tester.pump();

      // 1. 100% 小图：左键可拖出桌面左/上边界，不触发翻页也不调用 OS setBounds。
      final smallDrag = await tester.startGesture(
        const Offset(900, 400),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await smallDrag.moveBy(const Offset(-700, -300));
      await smallDrag.up();
      await tester.pump();
      const movedSmall = Rect.fromLTWH(-140, -80, 800, 600);
      expect(state.windowBounds, movedSmall);
      expect(state.stageRectNotifier.value, movedSmall);
      expect((regionCalls.last['x']! as num).toDouble(), -140);
      expect((regionCalls.last['y']! as num).toDouble(), -80);
      expect(folder.index, 0);
      expect(nativeDragCalls, 0);
      expect(wmBoundsCalls, isEmpty);

      // 2. 100% 竖长图（上下超桌面）：左右立即可拖出桌面，上下先图内平移再拖出桌面。
      const tallStage = Rect.fromLTWH(560, 0, 800, 1040);
      state
        ..image = imgTall
        ..viewport = tallStage.size;
      state.tr
        ..scale = 1.0
        ..offset = const Offset(0, -480);
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: tallStage,
        hostWindowBounds: workArea,
      );
      await tester.pump();

      final tallDrag = await tester.startGesture(
        const Offset(900, 300),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await tallDrag.moveBy(const Offset(-700, 600));
      await tallDrag.up();
      await tester.pump();
      expect(state.windowBounds, const Rect.fromLTWH(-140, 120, 800, 1040));
      expect(state.tr.offset, Offset.zero);
      expect(folder.index, 0);

      // 3. 100% 横长图（左右超桌面）：上下立即可拖出桌面底缘。
      const wideStage = Rect.fromLTWH(0, 220, 1920, 600);
      state
        ..image = imgWide
        ..viewport = wideStage.size;
      state.tr
        ..scale = 1.0
        ..offset = const Offset(-290, 0);
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: wideStage,
        hostWindowBounds: workArea,
      );
      await tester.pump();

      final wideDrag = await tester.startGesture(
        const Offset(900, 400),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await wideDrag.moveBy(const Offset(0, 350));
      await wideDrag.up();
      await tester.pump();
      expect(state.windowBounds, const Rect.fromLTWH(0, 570, 1920, 600));
      expect(state.windowBounds!.bottom, greaterThan(workArea.bottom));

      // 4. 100% 全超大图：左键拖过边缘无缝滑出桌面；Alt+左键直接整体移出桌面。
      state
        ..image = imgHuge
        ..viewport = workArea.size;
      state.tr
        ..scale = 1.0
        ..offset = const Offset(-290, -480);
      state.setWindowMetricsForTest(
        workArea: workArea,
        windowBounds: workArea,
        hostWindowBounds: workArea,
      );
      await tester.pump();

      final hugeDrag = await tester.startGesture(
        const Offset(500, 300),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await hugeDrag.moveBy(const Offset(400, 600));
      await hugeDrag.up();
      await tester.pump();
      expect(state.windowBounds, const Rect.fromLTWH(110, 120, 1920, 1040));
      expect(state.tr.offset, Offset.zero);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      try {
        final altDrag = await tester.startGesture(
          const Offset(500, 300),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        await altDrag.moveBy(const Offset(100, 50));
        await altDrag.up();
        await tester.pump();
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      }
      expect(state.windowBounds, const Rect.fromLTWH(210, 170, 1920, 1040));
      expect(state.tr.offset, Offset.zero);

      // 5. 拖出桌面后打开设置面板，窗口自动回拉到工作区可见范围。
      state.setSettingsModalOpen(true);
      await tester.pump();
      expect(
        WindowFit.isBoundsWithinWorkArea(state.windowBounds!, workArea),
        isTrue,
      );
      state.setSettingsModalOpen(false);
      await tester.pump();

      expect(nativeDragCalls, 0);
      expect(wmBoundsCalls, isEmpty);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );
}
