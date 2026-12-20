// Cluster performance bench (step 0 of the optimisation plan): scripted fast zooms over a dense urban dataset,
// measured from the timeline and the Flutter frame timings. Run it in profile mode on a real
// device with tool/perf_bench.sh; the numbers of a debug run mean nothing.
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_unified_map/flutter_unified_map.dart';
import 'package:flutter_unified_map_marker_cluster/flutter_unified_map_marker_cluster.dart';
import 'package:flutter_unified_map_platform_interface/flutter_unified_map_platform_interface.dart'
    show UnifiedMapsPlatform;
import 'package:integration_test/integration_test.dart';

import 'support/harness.dart';
import 'support/macos_test_window.dart';
import 'support/perf.dart';
import 'support/recording_platform.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  holdMacOSTestWindowInFront();

  late UnifiedMapsPlatform real;
  late RecordingPlatform recorder;

  setUp(() {
    real = UnifiedMapsPlatform.instance;
    recorder = RecordingPlatform(real);
    UnifiedMapsPlatform.instance = recorder;
  });

  tearDown(() => UnifiedMapsPlatform.instance = real);

  testWidgets('cluster perf bench', timeout: const Timeout(Duration(minutes: 10)), (tester) async {
    if (recorder.supportsFlutterMapLayers) {
      markTestSkipped('flutter_map backend: the bench measures the native clustering path');
      return;
    }
    final bench = PerfBench(binding, label: 'example');
    final scene = _PerfScene(perfDataset());
    await tester.pumpWidget(scene.build());
    expect(await pumpUntil(tester, () => scene.ready), isTrue, reason: 'map ready');

    Future<void> settle() async {
      await settleMarkers(tester, recorder);
      // The engine prefetches the neighbouring levels once idle: let it finish, as a user pausing would.
      await pumpFor(tester, const Duration(milliseconds: 1500));
    }

    await settle();
    for (final scenario in perfScenarios) {
      for (final (city, center) in scenario.cities) {
        scene.controller.move(scenario.start(center), scenario.startZoom);
        await settle();
        await bench.measure(scenario, city, () async {
          for (final move in scenario.moves) {
            await scene.controller.animateTo(dest: scenario.target(center), zoom: move.zoom, duration: move.duration);
          }
          await pumpFor(tester, perfTail);
        });
      }
    }
    bench.finish();
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, const Duration(milliseconds: 200));
    scene.controller.dispose();
  });
}

/// A station layer before optimisation: same options, a badge whose picture arrives a moment after the
/// first build (like its SvgPicture), its size class and its icon key made of the exact count and state mix.
class _PerfScene {
  _PerfScene(List<PerfPoint> points)
    : markers = [
        for (final p in points)
          Marker(
            key: ValueKey(p.id),
            point: p.point,
            rotate: true,
            width: 30,
            height: 30,
            iconKey: 'perf-pin-${p.state}',
            child: _PerfPin(p.state),
          ),
      ];

  final List<Marker> markers;
  final controller = MapController();
  var ready = false;

  Widget build() => MaterialApp(
    debugShowCheckedModeBanner: false,
    home: Scaffold(
      body: UnifiedMap(
        mapController: controller,
        options: MapOptions(
          initialCenter: perfScenarios.first.cities.first.$2,
          initialZoom: perfScenarios.first.startZoom,
          onMapReady: () => ready = true,
        ),
        children: [
          MarkerClusterLayerWidget(
            options: MarkerClusterLayerOptions(
              rotate: true,
              showPolygon: false,
              disableClusteringAtZoom: 10,
              centerMarkerOnClick: false,
              zoomToBoundsOnClick: false,
              spiderfyCluster: false,
              size: const Size.square(_PerfBadge.maxSize),
              clusterIconKey: _clusterIconKey,
              padding: const EdgeInsets.only(left: 50, right: 50, top: 100, bottom: 100),
              markers: markers,
              builder: (context, markers) {
                final count = markers.length;
                if (count == 1) return markers.first.child;
                return _PerfBadge(counts: _stateCounts(markers), count: count);
              },
            ),
          ),
        ],
      ),
    ),
  );
}

const _stateColors = [Color(0xFF2E7D32), Color(0xFFC62828), Color(0xFF757575), Color(0xFF1565C0), Color(0xFFEF6C00)];

List<int> _stateCounts(List<Marker> markers) {
  final counts = List.filled(perfStateCount, 0);
  for (final marker in markers) {
    counts[(marker.child as _PerfPin).state]++;
  }
  return counts;
}

Object _clusterIconKey(List<Marker> markers) => 'perf-cluster-${markers.length}-${_stateCounts(markers).join('.')}';

class _PerfPin extends StatelessWidget {
  const _PerfPin(this.state);

  final int state;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: _stateColors[state],
      shape: BoxShape.circle,
      border: Border.all(color: Colors.white, width: 3),
    ),
  );
}

class _PerfBadge extends StatefulWidget {
  const _PerfBadge({required this.counts, required this.count});

  static const double maxSize = 67;

  final List<int> counts;
  final int count;

  double get size => count < 10 ? 37 : (count < 100 ? 49 : (count < 1000 ? 57 : 67));

  @override
  State<_PerfBadge> createState() => _PerfBadgeState();
}

class _PerfBadgeState extends State<_PerfBadge> {
  var _pictureReady = false;

  @override
  void initState() {
    super.initState();
    Future<void>.delayed(Duration.zero, () {
      if (mounted) setState(() => _pictureReady = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    var dominant = 0;
    for (var i = 1; i < perfStateCount; i++) {
      if (widget.counts[i] > widget.counts[dominant]) dominant = i;
    }
    return Stack(
      alignment: Alignment.center,
      children: [
        SizedBox.square(
          dimension: size,
          child: _pictureReady
              ? DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF0D2B4E),
                    border: Border.all(color: _stateColors[dominant].withValues(alpha: .35), width: size * .12),
                  ),
                )
              : null,
        ),
        CustomPaint(
          size: Size.square(size),
          painter: _RingPainter(widget.counts, widget.count, radius: size * .38),
        ),
        Text(
          '${widget.count}',
          style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

class _RingPainter extends CustomPainter {
  const _RingPainter(this.counts, this.total, {required this.radius});

  final List<int> counts;
  final int total;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    final rect = Rect.fromCircle(center: size.center(Offset.zero), radius: radius - 1.5);
    var start = -math.pi / 2;
    for (var state = 0; state < perfStateCount; state++) {
      if (counts[state] == 0) continue;
      final sweep = 2 * math.pi * counts[state] / total;
      canvas.drawArc(rect, start, sweep, false, ring..color = _stateColors[state]);
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.total != total || old.radius != radius;
}
