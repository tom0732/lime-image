import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:limeimage/core/platform_ops.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('limeimage/platform');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('getBootstrapInfo falls back safely without native handler', () async {
    final info = await PlatformOps.getBootstrapInfo();
    expect(info.nativeSingleInstance, isFalse);
    expect(info.initialBoundsApplied, isFalse);
    expect(info.initialStageWindow, isFalse);
  });

  test('getBootstrapInfo parses native bootstrap flags on Windows', () async {
    if (!Platform.isWindows) return;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getBootstrapInfo') {
            return <String, Object>{
              'nativeSingleInstance': true,
              'initialBoundsApplied': true,
              'initialStageWindow': true,
            };
          }
          return null;
        });

    final info = await PlatformOps.getBootstrapInfo();
    expect(info.nativeSingleInstance, isTrue);
    expect(info.initialBoundsApplied, isTrue);
    expect(info.initialStageWindow, isTrue);
  });

  test('initChannel consumes pending files from native bootstrap', () async {
    if (!Platform.isWindows) return;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'consumePendingFiles') {
            return <Object?>['C:\\pics\\first.png', 'C:\\pics\\second.jpg'];
          }
          return null;
        });

    final received = Completer<List<String>>();
    final sub = PlatformOps.openFileEvents.listen((files) {
      if (!received.isCompleted) received.complete(files);
    });
    addTearDown(sub.cancel);

    PlatformOps.initChannel();
    final files = await received.future.timeout(const Duration(seconds: 2));
    expect(files, ['C:\\pics\\first.png', 'C:\\pics\\second.jpg']);
  });
}
