import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/models/settings.dart';
import 'package:limeimage/services/folder_service.dart';
import 'package:limeimage/services/image_service.dart';
import 'package:limeimage/services/settings_service.dart';
import 'package:limeimage/state/viewer_state.dart';
import 'package:limeimage/ui/image_canvas.dart';

class _FakeSettingsService extends Fake implements SettingsService {
  @override
  final Settings settings = Settings()..showHud = true;
}

class _FakeMarksService extends Fake implements MarksService {}

class _FakeImageService extends Fake implements ImageService {}

void main() {
  test('showToast and setStripZoom skip full ViewerState rebuild', () {
    final settingsService = _FakeSettingsService();
    final folder = FolderService(settingsService.settings);
    final state = ViewerState(
      settingsService: settingsService,
      folder: folder,
      images: _FakeImageService(),
      marks: _FakeMarksService(),
    )..viewport = const Size(800, 600);

    var rebuilds = 0;
    var hudChanges = 0;
    var transformChanges = 0;
    state.addListener(() => rebuilds++);
    state.hudNotifier.addListener(() => hudChanges++);
    state.transformTick.addListener(() => transformChanges++);

    state.showToast('120%');
    expect(state.hudMessage, '120%');
    expect(hudChanges, 1);
    expect(rebuilds, 0);

    state.setStripZoom(1.5, focal: const Offset(400, 300));
    expect(transformChanges, 1);
    expect(hudChanges, 2);
    expect(rebuilds, 0);

    state.clearToast();
    expect(state.hudMessage, isNull);
    expect(rebuilds, 0);

    state.dispose();
    folder.dispose();
  });

  test('ImagePainter repaints on opacity change without Opacity layer', () {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final bitmap = picture.toImageSync(4, 4);
    picture.dispose();

    final decoded = DecodedImage(
      path: 'a.png',
      naturalWidth: 4,
      naturalHeight: 4,
      decodedWidth: 4,
      frames: [AnimFrame(bitmap, Duration.zero)],
      orientation: 1,
      fileBytes: 64,
      truncatedFrames: false,
    );

    final a = ImagePainter(
      image: decoded,
      second: null,
      scale: 1,
      offset: Offset.zero,
      quarter: 0,
      flipH: false,
      flipV: false,
      quality: FilterQuality.low,
      frameIndex: 0,
      gap: 0,
      rtl: false,
      opacity: 0.5,
    );
    final b = ImagePainter(
      image: decoded,
      second: null,
      scale: 1,
      offset: Offset.zero,
      quarter: 0,
      flipH: false,
      flipV: false,
      quality: FilterQuality.low,
      frameIndex: 0,
      gap: 0,
      rtl: false,
      opacity: 1.0,
    );

    expect(a.shouldRepaint(b), isTrue);
    expect(b.shouldRepaint(b), isFalse);
    decoded.dispose();
  });
}
