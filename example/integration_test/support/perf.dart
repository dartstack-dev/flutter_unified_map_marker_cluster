// Cluster performance bench: dataset, scenarios and timeline analysis.
import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform, kProfileMode;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter_unified_map/flutter_unified_map.dart' show LatLng;
import 'package:integration_test/integration_test.dart';

// ── Dataset ──────────────────────────────────────────────────────────────────

/// A bench point: id, position and one of [perfStateCount] states.
typedef PerfPoint = ({String id, LatLng point, int state});

const perfStateCount = 5;
const perfPointCount = 6000;

/// Name, centre, number of points and spread in degrees: dense metropolitan areas, Italy first.
const _cities = <(String, double, double, int, double)>[
  ('Milano', 45.464, 9.190, 420, 0.35),
  ('Roma', 41.903, 12.496, 300, 0.30),
  ('Napoli', 40.852, 14.268, 220, 0.25),
  ('Torino', 45.070, 7.687, 200, 0.25),
  ('Bologna', 44.494, 11.343, 200, 0.30),
  ('Paris', 48.857, 2.352, 360, 0.30),
  ('Lyon', 45.764, 4.836, 150, 0.25),
  ('Marseille', 43.296, 5.370, 130, 0.25),
  ('München', 48.137, 11.575, 260, 0.30),
  ('Berlin', 52.520, 13.405, 240, 0.30),
  ('Hamburg', 53.551, 9.993, 150, 0.25),
  ('Köln', 50.938, 6.960, 200, 0.30),
  ('Madrid', 40.417, -3.704, 220, 0.30),
  ('Barcelona', 41.385, 2.173, 180, 0.25),
  ('Wien', 48.208, 16.373, 160, 0.25),
  ('Praha', 50.075, 14.438, 140, 0.25),
  ('Warszawa', 52.230, 21.012, 160, 0.30),
  ('Bruxelles', 50.850, 4.352, 130, 0.25),
  ('Amsterdam', 52.368, 4.904, 150, 0.25),
  ('Zürich', 47.377, 8.541, 110, 0.20),
  ('Budapest', 47.498, 19.040, 120, 0.25),
];

/// [perfPointCount] points, the same on every run: Gaussian city clusters plus points scattered over Europe. States
/// are skewed like real data (mostly open, a few of each other state), so cluster badges mix them.
List<PerfPoint> perfDataset() {
  final random = math.Random(20261219);
  double gaussian() {
    final u = 1 - random.nextDouble();
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * random.nextDouble());
  }

  int state() {
    final r = random.nextDouble();
    return r < .70 ? 0 : (r < .80 ? 1 : (r < .88 ? 2 : (r < .95 ? 3 : 4)));
  }

  final points = <PerfPoint>[];
  for (final (_, lat, lon, count, spread) in _cities) {
    for (var i = 0; i < count; i++) {
      final point = LatLng(lat + gaussian() * spread, lon + gaussian() * spread * 1.4);
      points.add((id: 'p${points.length}', point: point, state: state()));
    }
  }
  while (points.length < perfPointCount) {
    final point = LatLng(37 + random.nextDouble() * 22, -8 + random.nextDouble() * 32);
    points.add((id: 'p${points.length}', point: point, state: state()));
  }
  return points;
}

// ── Scenarios ────────────────────────────────────────────────────────────────

typedef PerfMove = ({double zoom, Duration duration});

/// A scripted zoom, played once over each of its [cities]: each scenario has its own cities, so the icons one
/// scenario rendered do not make the next one look faster.
class PerfScenario {
  const PerfScenario(
    this.id,
    this.label,
    this.startZoom,
    this.moves,
    this.cities, {
    this.startOffset = (0, 0),
    this.toPoint = false,
  });

  final String id;
  final String label;
  final double startZoom;
  final List<PerfMove> moves;
  final List<(String, LatLng)> cities;

  /// Latitude and longitude, in degrees, from the city centre to where the camera starts.
  final (double, double) startOffset;

  /// Whether the moves go to the bench point nearest to the city centre, as a tap on a search result does, rather
  /// than to the centre itself.
  final bool toPoint;

  Duration get gesture => moves.fold(Duration.zero, (sum, move) => sum + move.duration);

  LatLng start(LatLng center) => LatLng(center.latitude + startOffset.$1, center.longitude + startOffset.$2);

  LatLng target(LatLng center) => toPoint ? _nearestPoint(center) : center;
}

final _dataset = perfDataset();

LatLng _nearestPoint(LatLng center) {
  double distance(LatLng p) =>
      math.pow(p.latitude - center.latitude, 2) + math.pow(p.longitude - center.longitude, 2).toDouble();
  return _dataset.map((p) => p.point).reduce((a, b) => distance(a) <= distance(b) ? a : b);
}

const perfScenarios = <PerfScenario>[
  PerfScenario(
    'A',
    '+1 niveau en 300 ms',
    7,
    [(zoom: 8, duration: Duration(milliseconds: 300))],
    [('Milano', LatLng(45.464, 9.190)), ('Paris', LatLng(48.857, 2.352)), ('München', LatLng(48.137, 11.575))],
  ),
  PerfScenario(
    'B',
    '+3 niveaux en 600 ms',
    6,
    [(zoom: 9, duration: Duration(milliseconds: 600))],
    [('Roma', LatLng(41.903, 12.496)), ('Berlin', LatLng(52.520, 13.405)), ('Madrid', LatLng(40.417, -3.704))],
  ),
  PerfScenario(
    'C',
    'aller-retour 8 > 5 > 8',
    8,
    [(zoom: 5, duration: Duration(milliseconds: 400)), (zoom: 8, duration: Duration(milliseconds: 400))],
    [('Lyon', LatLng(45.764, 4.836)), ('Wien', LatLng(48.208, 16.373)), ('Barcelona', LatLng(41.385, 2.173))],
  ),
  PerfScenario(
    'D',
    'zoom sur un point 6 > 16 en 500 ms',
    6,
    [(zoom: 16, duration: Duration(milliseconds: 500))],
    [('Napoli', LatLng(40.852, 14.268)), ('Torino', LatLng(45.070, 7.687)), ('Hamburg', LatLng(53.551, 9.993))],
    startOffset: (1.5, -2.0),
    toPoint: true,
  ),
  PerfScenario(
    'E',
    'dézoom brusque 13 > 6 en 500 ms',
    13,
    [(zoom: 6, duration: Duration(milliseconds: 500))],
    [('Köln', LatLng(50.938, 6.960)), ('Praha', LatLng(50.075, 14.438)), ('Warszawa', LatLng(52.230, 21.012))],
  ),
];

/// What a segment keeps running after its gesture: the split, the transition and the icons that come late.
const perfTail = Duration(milliseconds: 2500);

// ── Bench ────────────────────────────────────────────────────────────────────

/// Records one timeline and the Flutter frame timings per measured segment, then reports
/// them through `binding.reportData['cluster_perf']` (written on the host by test_driver/perf_driver.dart) and as a
/// table in the log.
class PerfBench {
  PerfBench(this.binding, {required this.label});

  final IntegrationTestWidgetsFlutterBinding binding;
  final String label;
  final _segments = <Map<String, Object?>>[];

  Future<void> measure(PerfScenario scenario, String city, Future<void> Function() action) async {
    final frames = <FrameTiming>[];
    void onTimings(List<FrameTiming> timings) => frames.addAll(timings);
    SchedulerBinding.instance.addTimingsCallback(onTimings);
    var startMicros = 0;
    final timeline = await binding.traceTimeline(() async {
      startMicros = Timeline.now;
      Timeline.instantSync('Bench.segment', arguments: {'scenario': scenario.id, 'city': city});
      await action();
    }, streams: const ['Dart', 'GC']);
    SchedulerBinding.instance.removeTimingsCallback(onTimings);
    final traceEvents = [
      for (final event in (timeline.toJson()['traceEvents'] as List? ?? const []))
        if (event is Map) event.cast<String, Object?>(),
    ];
    final events = traceEvents.where((e) => _names.contains(e['name'])).toList()
      ..sort((a, b) => _num(a['ts']).compareTo(_num(b['ts'])));
    final uiThread = traceEvents.where((e) => e['name'] == 'Bench.segment').firstOrNull?['tid'];
    final segment = analyzeSegment(
      scenario: scenario,
      city: city,
      events: events,
      startMicros: startMicros,
      frames: frames,
      gcPauses: _pauses(traceEvents.where((e) => e['cat'] == 'GC' && e['tid'] == uiThread)),
    );
    _segments.add(segment);
    debugPrint('[perf] ${scenario.id} $city ${jsonEncode(segment['summary'])}');
  }

  /// Puts the report in `reportData` and prints the table.
  void finish() {
    final report = <String, Object?>{
      'label': label,
      'platform': defaultTargetPlatform.name,
      'os': Platform.operatingSystemVersion,
      'profileMode': kProfileMode,
      'points': perfPointCount,
      'date': DateTime.now().toIso8601String(),
      'scenarios': {for (final s in perfScenarios) s.id: _scenarioSummary(s)},
      'segments': _segments,
    };
    (binding.reportData ??= <String, dynamic>{})['cluster_perf'] = report;
    for (final line in perfTable(report)) {
      debugPrint(line);
    }
  }

  Map<String, Object?> _scenarioSummary(PerfScenario scenario) {
    final summaries = [
      for (final s in _segments)
        if (s['scenario'] == scenario.id) s['summary']! as Map<String, Object?>,
    ];
    if (summaries.isEmpty) return const {};
    return {
      'label': scenario.label,
      for (final key in summaries.first.keys) key: _median([for (final s in summaries) _num(s[key])]),
    };
  }
}

const _names = {
  'Bench.segment',
  'ClusterEngine.recluster',
  'MarkerPublisher.publish',
  'MarkerPublisher.superseded',
  'MarkerPublisher.apply',
  'MarkerPublisher.exact',
  'WidgetRasterizer.render',
  'WidgetRasterizer.dropped',
  'LayerRegistry.updateMarkers',
};

// ── Analysis ─────────────────────────────────────────────────────────────────

/// One measured segment. `levelChanges` follows each reclustering that changed the cluster level to the publication
/// it started: applied (after how long, with or without a transition) or superseded by a newer one. `summary` holds
/// the numbers the report compares, all flat so scenarios can take their medians.
Map<String, Object?> analyzeSegment({
  required PerfScenario scenario,
  required String city,
  required List<Map<String, Object?>> events,
  required int startMicros,
  required List<FrameTiming> frames,
  List<({num start, num micros})> gcPauses = const [],
}) {
  Iterable<Map<String, Object?>> named(String name) => events.where((e) => e['name'] == name);
  Map<String, Object?> args(Map<String, Object?> e) => (e['args'] as Map?)?.cast<String, Object?>() ?? const {};
  num ts(Map<String, Object?> e) => _num(e['ts']);
  double msFromStart(Map<String, Object?> e) => (ts(e) - startMicros) / 1000;
  String generationKey(Map<String, Object?> e) => '${args(e)['layer']}#${args(e)['generation']}';

  final publishes = named('MarkerPublisher.publish').toList();
  final applied = {for (final e in named('MarkerPublisher.apply')) generationKey(e): e};
  final superseded = {for (final e in named('MarkerPublisher.superseded')) generationKey(e): e};

  final levelChanges = <Map<String, Object?>>[];
  for (final recluster in named('ClusterEngine.recluster').where((e) => _bool(args(e)['levelChanged']))) {
    final a = args(recluster);
    final end = ts(recluster);
    final begin = end - _num(a['micros']) - 1;
    final publish = publishes.lastWhereOrNull(
      (p) => '${args(p)['layer']}' == '${a['layer']}' && ts(p) >= begin && ts(p) <= end,
    );
    final key = publish == null ? null : generationKey(publish);
    final apply = applied[key];
    final dropped = superseded[key];
    levelChanges.add({
      'atMs': _round(msFromStart(recluster)),
      'level': a['level'],
      'duringMove': _bool(a['duringMove']),
      'elements': a['elements'],
      'onScreen': a['onScreen'],
      'specs': a['specs'],
      'reclusterMs': _round(_num(a['micros']) / 1000),
      'icons': publish == null ? null : args(publish)['icons'],
      'missingIcons': publish == null ? null : args(publish)['missing'],
      'outcome': publish == null
          ? 'unpublished'
          : (apply != null ? 'applied' : (dropped != null ? 'superseded' : 'pending')),
      'waitMs': _round(_num(args(apply ?? dropped ?? const {})['waitMicros']) / 1000),
      'animated': apply != null && _bool(args(apply)['transition']),
      'animatedIds': a['animatedIds'] ?? -1,
      'appliedAtMs': apply == null ? null : _round(msFromStart(apply)),
      'provisional': apply == null ? 0 : _num(args(apply)['provisional']),
    });
  }

  final renders = named('WidgetRasterizer.render').map(args).toList();
  final updates = named('LayerRegistry.updateMarkers').map(args).toList();
  final applies = named('MarkerPublisher.apply').toList();
  final changesApplied = levelChanges.where((c) => c['outcome'] == 'applied').toList();
  final gestureMs = scenario.gesture.inMicroseconds / 1000;
  final lastApplyMs = applies.isEmpty ? 0.0 : msFromStart(applies.last);

  final build = [for (final f in frames) f.buildDuration.inMicroseconds / 1000];
  final raster = [for (final f in frames) f.rasterDuration.inMicroseconds / 1000];
  final total = [for (final f in frames) f.totalSpan.inMicroseconds / 1000];
  final vsync = [for (final f in frames) f.vsyncOverhead.inMicroseconds / 1000];

  final summary = <String, num>{
    'levelChanges': levelChanges.length,
    'levelChangesApplied': changesApplied.length,
    'levelChangesSuperseded': levelChanges.where((c) => c['outcome'] == 'superseded').length,
    'levelChangesAnimated': changesApplied.where((c) => c['animated'] == true).length,
    'maxLevelWaitMs': _round(_max([for (final c in changesApplied) _num(c['waitMs'])])),
    'missingIconsAtLevelChange': _sum([for (final c in levelChanges) _num(c['missingIcons'])]),
    'lastApplyMs': _round(lastApplyMs),
    'lastApplyAfterGestureMs': _round(math.max(0, lastApplyMs - gestureMs)),
    // The last level change on the map: what the user waits for (a fill after it is out of sight).
    'lastLevelApplyAfterGestureMs': _round(
      math.max(0, changesApplied.map((c) => _num(c['appliedAtMs'])).fold<num>(0, math.max) - gestureMs),
    ),
    'reclusters': named('ClusterEngine.recluster').length,
    'reclusterMsMax': _round(_max([for (final e in named('ClusterEngine.recluster')) _num(args(e)['micros']) / 1000])),
    'publishes': publishes.length,
    'superseded': superseded.length,
    'renders': renders.length,
    'capturesPerRender': _round(
      renders.isEmpty ? 0 : _sum([for (final r in renders) _num(r['captures'])]) / renders.length,
    ),
    'unsettledRenders': renders.where((r) => !_bool(r['settled'])).length,
    'droppedRenders': named('WidgetRasterizer.dropped').length,
    // Markers shown with a placeholder icon when their generation reached the map, and the longest wait for the
    // exact icons that replaced them.
    'provisionalIcons': _sum([for (final e in applies) _num(args(e)['provisional'])]),
    'exactIconsMsMax': _round(
      _max([for (final e in named('MarkerPublisher.exact')) _num(args(e)['waitMicros']) / 1000]),
    ),
    'renderUiMs': _round(_sum([for (final r in renders) _num(r['uiMicros']) / 1000])),
    'renderPngMs': _round(_sum([for (final r in renders) _num(r['pngMicros']) / 1000])),
    'renderTotalMsP50': _round(_percentile([for (final r in renders) _num(r['totalMicros']) / 1000], .5)),
    'renderQueueMsMax': _round(_max([for (final r in renders) _num(r['queueMicros']) / 1000])),
    'pngKb': _round(_sum([for (final r in renders) _num(r['pngBytes'])]) / 1024),
    'updates': updates.length,
    'animatedUpdates': updates.where((u) => _bool(u['animated'])).length,
    'animatedMarkers': _sum([
      for (final u in updates)
        if (_bool(u['animated'])) _num(u['appearFrom']) + _num(u['disappearTo']),
    ]),
    'updateRoundTripMsMax': _round(_max([for (final u in updates) _num(u['roundTripMicros']) / 1000])),
    'frames': frames.length,
    'jankFrames': total.where((t) => t > 1000 / 60).length,
    'buildMsP90': _round(_percentile(build, .9)),
    'buildMsMax': _round(_max(build)),
    'rasterMsMax': _round(_max(raster)),
    'vsyncOverheadMsMax': _round(_max(vsync)),
    // Collections that stopped the UI isolate, and the slow frames one of them overlapped.
    'gcPauses': gcPauses.length,
    'gcPauseMsMax': _round(_max([for (final p in gcPauses) p.micros / 1000])),
    'gcPauseMsSum': _round(_sum([for (final p in gcPauses) p.micros / 1000])),
    'jankFramesWithGc': frames.where((f) {
      if (f.totalSpan.inMicroseconds <= 1e6 / 60) return false;
      final begin = f.timestampInMicroseconds(FramePhase.vsyncStart);
      final end = f.timestampInMicroseconds(FramePhase.rasterFinish);
      return gcPauses.any((p) => p.start < end && p.start + p.micros > begin);
    }).length,
  };

  return {
    'scenario': scenario.id,
    'city': city,
    'gestureMs': gestureMs,
    'summary': summary,
    'levelChanges': levelChanges,
  };
}

/// The report as a table: one row per scenario (medians over the cities), the numbers that answer "does the split
/// animate" and "how long does it take".
List<String> perfTable(Map<String, Object?> report) {
  const columns = <(String, String)>[
    ('levelChanges', 'niveaux'),
    ('levelChangesAnimated', 'animés'),
    ('levelChangesSuperseded', 'supplantés'),
    ('maxLevelWaitMs', 'attente max ms'),
    ('lastApplyAfterGestureMs', 'fin après geste ms'),
    ('missingIconsAtLevelChange', 'icônes manquantes'),
    ('renders', 'rendus'),
    ('capturesPerRender', 'captures/rendu'),
    ('renderUiMs', 'UI rendu ms'),
    ('jankFrames', 'frames > 16 ms'),
  ];
  final scenarios = (report['scenarios']! as Map).cast<String, Object?>();
  final lines = <String>[
    '[perf] ${report['label']} ${report['platform']} ${report['os']} profile=${report['profileMode']}',
    '[perf] scénario | ${columns.map((c) => c.$2).join(' | ')}',
  ];
  for (final MapEntry(key: id, value: values) in scenarios.entries) {
    final row = (values! as Map).cast<String, Object?>();
    lines.add('[perf] $id ${row['label']} | ${columns.map((c) => '${row[c.$1] ?? '-'}').join(' | ')}');
  }
  return lines;
}

// ── Helpers ──────────────────────────────────────────────────────────────────

/// Duration events, complete (`X`) or begin/end pairs.
List<({num start, num micros})> _pauses(Iterable<Map<String, Object?>> events) {
  final pauses = <({num start, num micros})>[];
  final open = <Object?, List<num>>{};
  for (final e in events.toList()..sort((a, b) => _num(a['ts']).compareTo(_num(b['ts'])))) {
    switch (e['ph']) {
      case 'X':
        pauses.add((start: _num(e['ts']), micros: _num(e['dur'])));
      case 'B':
        (open[e['name']] ??= []).add(_num(e['ts']));
      case 'E':
        final begins = open[e['name']];
        if (begins != null && begins.isNotEmpty) {
          final begin = begins.removeLast();
          pauses.add((start: begin, micros: _num(e['ts']) - begin));
        }
    }
  }
  return pauses;
}

num _num(Object? value) => value is num ? value : (num.tryParse('$value') ?? 0);

bool _bool(Object? value) => value == true || value == 'true';

num _sum(Iterable<num> values) => values.fold<num>(0, (sum, v) => sum + v);

num _max(Iterable<num> values) => values.fold<num>(0, math.max);

num _percentile(List<num> values, double q) {
  if (values.isEmpty) return 0;
  final sorted = [...values]..sort();
  return sorted[math.min(sorted.length - 1, (q * sorted.length).floor())];
}

num _median(List<num> values) => _percentile(values, .5);

num _round(num value) => (value * 10).round() / 10;

extension<T> on List<T> {
  T? lastWhereOrNull(bool Function(T) test) {
    for (var i = length - 1; i >= 0; i--) {
      if (test(this[i])) return this[i];
    }
    return null;
  }
}
