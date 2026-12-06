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

class _Marks extends Fake implements MarksService {}

class _FakeImages extends Fake implements ImageService {
  @override
  final Set<String> keepAlive = {};

  @override
  void cancelPrefetch() {}

  @override
  void pin(String path) {}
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
}
