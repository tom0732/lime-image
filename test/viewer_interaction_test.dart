import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/platform_ops.dart';
import 'package:limeimage/l10n/strings.dart';
import 'package:limeimage/models/app_action.dart';
import 'package:limeimage/models/enums.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:limeimage/services/settings_service.dart';
import 'package:limeimage/state/viewer_state.dart';
import 'package:limeimage/ui/app.dart';
import 'package:limeimage/ui/image_canvas.dart';
import 'package:limeimage/ui/side_nav_buttons.dart';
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

  @override
  int get count => 0;
}

class _FakeImages extends Fake implements ImageService {
  _FakeImages([this.entries = const {}]);

  final Map<String, DecodedImage> entries;

  @override
  final Set<String> keepAlive = {};

  @override
  void cancelPrefetch() {}

  @override
  void pin(String path) {}

  @override
  Future<void> prefetch(Iterable<String> paths, int targetWidth) async {}

  @override
  Future<DecodedImage> load(String path, {required int targetWidth}) async =>
      entries[path]!;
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
    'SideNavButtons show independently on middle edges, navigate, and leave zone draggable',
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
        ..titleBarAutoHide = true
        ..showSideNavButtons = true
        ..wrapAround = true;
      final imgA = _makeDecoded(800, 600);
      final imgB = _makeDecoded(800, 600);
      final imgC = _makeDecoded(800, 600);
      final images = _FakeImages({'a.png': imgA, 'b.png': imgB, 'c.png': imgC});
      final folder = FolderService(settingsService.settings)
        ..entries = [FileEntry('a.png'), FileEntry('b.png'), FileEntry('c.png')]
        ..index = 0;
      final state =
          ViewerState(
              settingsService: settingsService,
              folder: folder,
              images: images,
              marks: _Marks(),
            )
            ..image = imgA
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
            child: ListenableBuilder(
              listenable: state,
              builder: (_, _) => ViewerPage(state: state),
            ),
          ),
        ),
      );
      await tester.pump();

      SideNavButton prevBtn() => tester.widget<SideNavButton>(
        find.byKey(const ValueKey('sideNavPrev')),
      );
      SideNavButton nextBtn() => tester.widget<SideNavButton>(
        find.byKey(const ValueKey('sideNavNext')),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 300));
      await tester.pump();
      expect(prevBtn().visible, isFalse);
      expect(nextBtn().visible, isFalse);

      // 靠近左上角（非中部高度）不显示
      await mouse.moveTo(const Offset(30, 40));
      await tester.pump();
      expect(prevBtn().visible, isFalse);
      expect(nextBtn().visible, isFalse);

      // 靠近左侧中部：仅左按钮显示
      await mouse.moveTo(const Offset(36, 300));
      await tester.pump();
      expect(prevBtn().visible, isTrue);
      expect(nextBtn().visible, isFalse);

      // 靠近右侧中部：仅右按钮显示，连点两次切换两张图且不触发拖窗
      await mouse.moveTo(const Offset(764, 300));
      await tester.pump();
      expect(prevBtn().visible, isFalse);
      expect(nextBtn().visible, isTrue);

      await tester.tap(find.byKey(const ValueKey('sideNavNext')));
      await tester.pumpAndSettle();
      expect(folder.index, 1);
      await tester.tap(find.byKey(const ValueKey('sideNavNext')));
      await tester.pumpAndSettle();
      expect(folder.index, 2);
      expect(calls.where((c) => c.method == 'beginWindowDrag'), isEmpty);

      // 移至左侧中部点击左按钮返回上一张
      await mouse.moveTo(const Offset(36, 300));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('sideNavPrev')));
      await tester.pumpAndSettle();
      expect(folder.index, 1);

      // 关闭循环翻页且位于首张时，左按钮自动隐藏
      settingsService.settings.wrapAround = false;
      await state.goToIndex(0);
      await tester.pump();
      await mouse.moveTo(const Offset(36, 300));
      await tester.pump();
      expect(prevBtn().visible, isFalse);

      // 切到漫画模式隐藏两侧按钮；切回后关闭设置开关也隐藏
      state.mode = ViewMode.comic;
      await mouse.moveTo(const Offset(764, 300));
      await tester.pump();
      expect(nextBtn().visible, isFalse);

      state.mode = ViewMode.autoFit;
      settingsService.settings.showSideNavButtons = false;
      await mouse.moveTo(const Offset(764, 300));
      await tester.pump();
      expect(nextBtn().visible, isFalse);

      // 开启后在右侧热区空白处（避开 44px 圆按钮本体）拖动仍正常触发桌面拖窗
      settingsService.settings.showSideNavButtons = true;
      await mouse.moveTo(const Offset(700, 300));
      await tester.pump();
      expect(nextBtn().visible, isTrue);
      final drag = await tester.startGesture(
        const Offset(700, 300),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await drag.moveBy(const Offset(-16, 12));
      await tester.pump();
      expect(calls.where((c) => c.method == 'beginWindowDrag').length, 1);
      await drag.up();
      await tester.pump();

      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'ImageCanvas smooth wheel & key zoom eases without rebuild and settles window after shrink',
    (tester) async {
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
      // 刚收敛尚未过 140ms 防抖时窗口暂未缩回
      expect(state.windowBounds, const Rect.fromLTWH(560, 220, 800, 600));
      // 140ms 防抖到期后静默收口贴紧缩小后的图片
      await tester.pump(const Duration(milliseconds: 160));
      expect(state.windowBounds!.width, lessThan(800));
      expect(state.windowBounds!.height, lessThan(600));
      expect(state.zoomSessionActive, isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    },
  );
}
