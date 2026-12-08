import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';

import '../../../dart/shalom/benchmark/observed_cache.dart' show runObservedCache;

/// Linux rlutter benchmark. Keep frames scheduled so event-loop stalls can
/// be compared with the intervals between actual Flutter frame callbacks.
Future<void> main() async {
  try {
    final binding = WidgetsFlutterBinding.ensureInitialized();
    runApp(const ColoredBox(color: Color(0xff303030)));
    final intervals = <int>[];
    final timings = <FrameTiming>[];
    Duration? previous;
    var sampling = false;
    var running = true;
    void frame(Duration timestamp) {
      if (sampling && previous != null) {
        intervals.add((timestamp - previous!).inMicroseconds);
      }
      previous = timestamp;
      if (running) binding.scheduleFrameCallback(frame);
    }
    binding.addTimingsCallback(timings.addAll);
    binding.scheduleFrameCallback(frame);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    previous = null;
    timings.clear();
    sampling = true;
    final result = await runObservedCache([
      Platform.environment['SHALOM_LIB']!,
      if (Platform.environment['SHALOM_BENCH_MODE'] == 'retained') '--retained',
    ]);
    sampling = false;
    running = false;
    // Profile engines batch the timing reports. Allow a final report to
    // arrive after sampling callbacks have stopped.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    intervals.sort();
    stdout.writeln(jsonEncode({
      ...result,
      'frame_intervals': intervals.length,
      if (intervals.isNotEmpty)
        'frame_interval_p95_ms': intervals[(intervals.length * .95).ceil() - 1] / 1000,
      'estimated_missed_60hz_vsyncs': intervals.fold<int>(0, (total, us) =>
          total + ((us / (1000000 / 60)).round() - 1).clamp(0, 1000000)),
      'reported_frame_timings': timings.length,
    }));
    exit(0);
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    exit(1);
  }
}
