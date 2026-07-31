// Standalone repro for the macOS external-texture leak. No thermion dependency.
//
// Mirrors thermion's copyPixelBuffer contract: the native adapter returns
// Unmanaged.passRetained(pixelBuffer) (a +1 the caller must release) and the
// test cycles register -> render N frames -> unregister, measuring phys_footprint.
//
// The decisive experiment is the frame-count sweep: if per-cycle drift scales
// with the number of composited frames, the leak is a per-copyPixelBuffer
// retain mismatch; if it's flat, it's a per-registration IOSurface pin.

import 'dart:io';

import 'package:flutter/material.dart' hide View;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _channel = MethodChannel('com.example.leak/texture');

Future<int> _register(int width, int height, {String mode = 'plain'}) async =>
    await _channel.invokeMethod<int>('register', {
      'width': width,
      'height': height,
      'mode': mode,
    }) as int;

Future<void> _frame(int id) =>
    _channel.invokeMethod<void>('frame', {'id': id});

Future<void> _unregister(int id) =>
    _channel.invokeMethod<void>('unregister', {'id': id});

Future<int> _physFootprint() async =>
    await _channel.invokeMethod<int>('physFootprint') as int;

Future<Map<String, int>> _counters() async {
  final raw = await _channel.invokeMethod<Map>('counters');
  return raw?.map((k, v) => MapEntry(k.toString(), (v as num).toInt())) ?? {};
}

Future<void> _resetCounters() => _channel.invokeMethod<void>('resetCounters');

const _width = 768;
const _height = 576;
// 768 * 576 * 4 = one full BGRA IOSurface.
final int _surfaceBytes = _width * _height * 4;

/// One register -> mount -> render [frames] frames -> unmount -> unregister cycle.
Future<void> _cycle(WidgetTester tester, int frames, {String mode = 'plain'}) async {
  final id = await _register(_width, _height, mode: mode);
  expect(id, isNot(0));

  await tester.pumpWidget(
    Center(
      child: SizedBox(
        width: _width.toDouble(),
        height: _height.toDouble(),
        child: Texture(textureId: id),
      ),
    ),
  );
  // Each pump composites the Texture layer -> one copyPixelBuffer call on the
  // raster thread.
  for (var i = 0; i < frames; i++) {
    await _frame(id);
    await tester.pump(const Duration(milliseconds: 16));
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  await tester.pumpAndSettle(const Duration(milliseconds: 200));

  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 16));
  await _unregister(id);
}

Future<void> _drain(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  await Future<void>.delayed(const Duration(milliseconds: 400));
}

/// Runs [cycles] cycles and reports the phys_footprint drift per cycle.
Future<int> _runProbe(
  WidgetTester tester, {
  required String label,
  required int frames,
  String mode = 'plain',
  int warmup = 4,
  int cycles = 10,
}) async {
  for (var i = 0; i < warmup; i++) {
    await _cycle(tester, frames, mode: mode);
  }
  await _drain(tester);
  final baseline = await _physFootprint();
  debugPrint(
    '[repro] $label mode=$mode frames=$frames baseline='
    '${(baseline / 1024 / 1024).toStringAsFixed(2)} MB',
  );
  var prev = baseline;
  for (var i = 0; i < cycles; i++) {
    await _cycle(tester, frames, mode: mode);
    await _drain(tester);
    final now = await _physFootprint();
    debugPrint(
      '[repro] $label cycle ${i + 1}/$cycles='
      '${(now / 1024 / 1024).toStringAsFixed(2)} MB '
      '(delta=${((now - prev) / 1024 / 1024).toStringAsFixed(2)} MB)',
    );
    prev = now;
  }
  await _drain(tester);
  final settled = await _physFootprint();
  final drift = settled - baseline;
  debugPrint(
    '[repro] $label frames=$frames TOTAL drift='
    '${(drift / 1024 / 1024).toStringAsFixed(2)} MB '
    '(${(drift / cycles / 1024 / 1024).toStringAsFixed(3)} MB/cycle, '
    '${(drift / cycles / _surfaceBytes).toStringAsFixed(2)} surfaces/cycle)',
  );
  return drift;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'control: plain CVPixelBuffer does not leak',
    (tester) async {
      final drift = await _runProbe(
        tester,
        label: 'plain',
        frames: 4,
        mode: 'plain',
        warmup: 2,
        cycles: 6,
      );
      debugPrint(
        '[repro] CONTROL plain drift/cycle='
        '${(drift / 6 / 1024 / 1024).toStringAsFixed(3)} MB',
      );
    },
    skip: !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'copyPixelBuffer retain/release balance (track mode)',
    (tester) async {
      // In track mode every copyPixelBuffer call creates a fresh CVPixelBuffer
      // with a release callback. After mount -> N frames -> unmount -> unregister
      // we compare created vs released: created == released means Flutter honors
      // the +1 contract and releases every buffer; created > released means it
      // pins them.
      await _resetCounters();
      const frames = 8;
      final id = await _register(_width, _height, mode: 'track');
      await tester.pumpWidget(
        Center(
          child: SizedBox(
            width: _width.toDouble(),
            height: _height.toDouble(),
            child: Texture(textureId: id),
          ),
        ),
      );
      for (var i = 0; i < frames; i++) {
        await _frame(id);
        await tester.pump(const Duration(milliseconds: 16));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      final beforeUnmount = await _counters();
      await tester.pumpWidget(const SizedBox.shrink());
      await _unregister(id);
      // Let the raster thread release whatever it still holds.
      await Future<void>.delayed(const Duration(seconds: 2));
      await tester.pumpAndSettle(const Duration(milliseconds: 500));
      await Future<void>.delayed(const Duration(seconds: 1));
      final after = await _counters();
      debugPrint(
        '[repro] track mode: created(before unmount)=${beforeUnmount['created']} '
        'released(before unmount)=${beforeUnmount['released']} | '
        'created(after)=${after['created']} released(after)=${after['released']} | '
        'pinned=${(after['created'] ?? 0) - (after['released'] ?? 0)}',
      );
    },
    skip: !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'metal-wrapper mode: mirrors thermion MetalTextureWrapper (CV+Metal stack)',
    (tester) async {
      // Same register/render/unregister cycle but the native adapter builds the
      // full CVMetalTextureCache + CVMetalTexture + MTLTexture stack and flushes
      // the cache on unregister, exactly like thermion's MetalTextureWrapper.
      // If this leaks where 'plain' did not, the bug is in that CV/Metal
      // wrapper machinery, not in Flutter's external-texture path.
      final drift = await _runProbe(
        tester,
        label: 'metal',
        frames: 4,
        mode: 'metal',
        warmup: 2,
        cycles: 6,
      );
      debugPrint(
        '[repro] metal mode TOTAL drift='
        '${(drift / 1024 / 1024).toStringAsFixed(2)} MB '
        '(${(drift / 6 / 1024 / 1024).toStringAsFixed(3)} MB/cycle, '
        '${(drift / 6 / _surfaceBytes).toStringAsFixed(2)} surfaces/cycle)',
      );
    },
    skip: !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'metal-noflush: CV+Metal stack WITHOUT flushCache on teardown',
    (tester) async {
      // Same CV/Metal stack as 'metal' but skip CVMetalTextureCacheFlush on
      // unregister. If the leak disappears here vs 'metal', flushCache is the
      // culprit; if it persists, the stack creation itself leaks.
      final drift = await _runProbe(
        tester,
        label: 'metal-noflush',
        frames: 4,
        mode: 'metal-noflush',
        warmup: 2,
        cycles: 6,
      );
      debugPrint(
        '[repro] metal-noflush mode TOTAL drift='
        '${(drift / 1024 / 1024).toStringAsFixed(2)} MB '
        '(${(drift / 6 / 1024 / 1024).toStringAsFixed(3)} MB/cycle, '
        '${(drift / 6 / _surfaceBytes).toStringAsFixed(2)} surfaces/cycle)',
      );
    },
    skip: !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  for (final m in ['metal-cache', 'metal-cvtext', 'metal-sharedcache']) {
    testWidgets(
      'component split: $m',
      (tester) async {
        final drift = await _runProbe(
          tester,
          label: m,
          frames: 4,
          mode: m,
          warmup: 2,
          cycles: 6,
        );
        debugPrint(
          '[repro] $m TOTAL drift='
          '${(drift / 1024 / 1024).toStringAsFixed(2)} MB '
          '(${(drift / 6 / 1024 / 1024).toStringAsFixed(3)} MB/cycle, '
          '${(drift / 6 / _surfaceBytes).toStringAsFixed(2)} surfaces/cycle)',
        );
      },
      skip: !Platform.isMacOS,
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
