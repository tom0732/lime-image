import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:limeimage/services/settings_service.dart';
import 'package:limeimage/state/viewer_state.dart';
import 'package:limeimage/ui/title_bar.dart';
import 'package:limeimage/ui/viewer_page.dart';

import 'helpers/fs_retry.dart';

class _Marks extends Fake implements MarksService {}

DecodedImage _makeDecoded() {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
  final picture = recorder.endRecording();
  final frame = picture.toImageSync(64, 64);
  picture.dispose();
  return DecodedImage(
    path: 'sample.png',
    naturalWidth: 64,
    naturalHeight: 64,
    decodedWidth: 64,
    frames: [AnimFrame(frame, Duration.zero)],
    orientation: 1,
    fileBytes: 128,
    truncatedFrames: false,
  );
}

void main() {
  test('title hide delay defaults to 200ms, custom delays survive loading', () {
    expect(Settings().titleBarHideDelayMs, 200);
    expect(Settings.fromJson({}).titleBarHideDelayMs, 200);
    expect(
      Settings.fromJson({'titleBarHideDelayMs': 500}).titleBarHideDelayMs,
      500,
    );
  });

  testWidgets('title hides after leaving above window and cancels on reentry', (
    tester,
  ) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('lime-title-'),
    ))!;
    final service = await SettingsService.load(directory: dir);
    final img = _makeDecoded();
    final state = ViewerState(
      settingsService: service,
      folder: FolderService(service.settings),
      images: ImageService(service.settings),
      marks: _Marks(),
    )..image = img;
    addTearDown(() async {
      state.dispose();
      service.dispose();
      img.dispose();
      await deleteTempDir(dir);
    });
    await tester.pumpWidget(MaterialApp(home: ViewerPage(state: state)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(200, 100));
    await mouse.moveTo(const Offset(200, 10));
    await tester.pump();
    bool visible() => tester.widget<TitleBar>(find.byType(TitleBar)).visible;
    expect(visible(), isTrue);
    await mouse.moveTo(const Offset(200, -10));
    await tester.pump(const Duration(milliseconds: 199));
    expect(visible(), isTrue);
    await tester.pump(const Duration(milliseconds: 1));
    expect(visible(), isFalse);

    await mouse.moveTo(const Offset(200, 10));
    await tester.pump();
    expect(visible(), isTrue);
    await mouse.moveTo(const Offset(200, -10));
    await tester.pump(const Duration(milliseconds: 100));
    await mouse.moveTo(const Offset(200, 10));
    await tester.pump(const Duration(milliseconds: 250));
    expect(visible(), isTrue);

    await mouse.moveTo(const Offset(200, 100));
    await tester.pump(const Duration(milliseconds: 200));
    expect(visible(), isFalse);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox());
  });
}
