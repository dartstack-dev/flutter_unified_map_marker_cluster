import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/widgets.dart';
import 'package:flutter_unified_map/plugin_api.dart';
import 'package:flutter_unified_map_platform_interface/flutter_unified_map_platform_interface.dart'
    show PlatformPolygon;

import '../core/cluster_index.dart';
import '../core/quick_hull.dart';
import '../marker_cluster_layer_options.dart';
import '../node/marker_cluster_node.dart';
import '../node/marker_node.dart';
import '../node/marker_or_cluster_node.dart';
import 'camera_fit.dart';
import 'spider.dart';
import 'transition_planner.dart';

/// The cluster level flutter_map_marker_cluster shows at [zoom]: the zoom rounded up, tolerating platforms that
/// report zoom 5 as 4.9999999 or 5.0000001.
int clusterLevel(double zoom) => (zoom - integerZoomEpsilon).ceil();

/// Clusters on the native maps (Android, iOS, macOS): the markers are clustered in Dart with
/// flutter_map_marker_cluster's algorithm and published as native markers. Splits, merges and spiderfies are native
/// marker transitions.
class NativeClusterEngine {
  /// Most markers published at once. Those on screen come first, then the nearest to the screen.
  static const maxPublished = 1500;

  /// How far (fraction of the viewport) the camera may move during a gesture before the area is clustered again.
  static const _moveThreshold = 0.25;
  static const _moveThrottle = Duration(milliseconds: 150);
  static const _zoomTolerance = 1e-3;

  /// Area clustered around the viewport while the camera moves, in viewports per side. Half a viewport still covers
  /// a pan until the next recluster (which happens at [_moveThreshold] = 0.25), so no area is ever revealed without
  /// markers; the settled camera clusters the full margin again (see [_onIdle]).
  static const _moveMargin = 0.5;

  /// How far past a level's boundary a gesture or an animation must zoom before the level changes, so that a pinch
  /// hovering on an integer zoom does not split and merge the clusters back and forth. A settled camera always shows
  /// the exact level.
  static const levelHysteresis = 0.05;

  /// Area of the generation a level change publishes first, in viewports per side; the rest of the area follows
  /// once its animation is over (see [_recluster]).
  static const _reducedMargin = 0.25;

  /// Most markers one level change animates, and the margin around the screen (in viewports) where a start or an
  /// end makes a change worth animating. The platforms move every animated marker on every frame, on the main
  /// thread: past a few hundred markers a Google Maps transition shows a handful of frames.
  static const maxAnimated = 150;
  static const _animatedMargin = 0.1;

  /// Most cluster icons rasterised ahead per settled camera, and how many at once.
  static const _prefetchLimit = 48;
  static const _prefetchConcurrency = 4;

  /// Shortest level change animation of a fast zoom, and the zoom speed (levels per second) past which level changes
  /// are not animated at all (see [_levelChangeDuration]): a camera animation onto a station or a fling crosses
  /// several levels faster than any of their animations could be seen.
  static const _minLevelAnimation = Duration(milliseconds: 150);
  static const _maxAnimatedZoomSpeed = 10.0;

  /// Longest glide of an appearing marker, in parts of the map's shorter side: a marker coming from a cluster farther
  /// away on screen (a jump of several levels, a camera animation that also pans) fades in in place instead of
  /// crossing the map. Leaving markers need no such limit: their glides are measured at the coarser zoom, where they
  /// are short.
  static const _maxGlide = 0.5;

  final String layerId;
  final String Function(Key? key, int index) markerId;
  final _clock = clock.stopwatch()..start();
  final _planner = TransitionPlanner();
  late MarkerPublisher _publisher = MarkerPublisher(layerId);

  MapLayerHost? _host;
  MapController? _listenedController;
  StreamSubscription<MapEvent>? _mapEvents;
  MarkerClusterLayerOptions? _options;
  ClusterIndex? _index;

  int? _requestedLevel;
  String? _requestedSpider;
  Duration? _pendingDuration;
  MapCamera? _reclusterCamera;
  bool _duringMove = false;
  double _lastAreaMargin = 1;
  bool _requestedReduced = false;
  bool _fillPending = false;
  Timer? _fillTimer;
  bool _capped = false;
  bool _warnedCap = false;
  final _sinceRecluster = clock.stopwatch();
  Timer? _throttle;
  Timer? _legsTimer;
  Timer? _polygonTimer;
  Spider? _spider;
  SpiderTarget? _spiderTarget;
  bool _animatingCamera = false;
  bool _legsPublished = false;
  List<MarkerSpec>? _reportedAgainst;
  final _reported = <String>{};
  final _looks = Expando<_ClusterLook>('cluster look');
  bool _polygonShown = false;
  ({ClusterIndex index, int level, MapCamera camera, int iconEpoch})? _prefetched;
  int _prefetchRun = 0;
  ({double zoom, Duration at})? _lastLive;
  double _zoomSpeed = 0;
  int? _aheadLevel;
  bool _disposed = false;

  NativeClusterEngine({required this.layerId, required this.markerId});

  MarkerClusterLayerOptions get _o => _options!;

  void attach(MapLayerHost host) {
    _host = host;
    host.liveCamera.addListener(_onLive);
    host.idleCamera.addListener(_onIdle);
    _listenToMapEvents(host);
  }

  /// Leaves [host], forgetting everything about what is on its map: the layer may move to another map.
  void detach(MapLayerHost host) {
    host.liveCamera.removeListener(_onLive);
    host.idleCamera.removeListener(_onIdle);
    _mapEvents?.cancel();
    _mapEvents = null;
    _listenedController = null;
    _throttle?.cancel();
    _cancelFill();
    _legsTimer?.cancel();
    _polygonTimer?.cancel();
    _publisher.dispose();
    _publisher = MarkerPublisher(layerId);
    _planner.reset();
    _requestedLevel = null;
    _requestedSpider = null;
    _pendingDuration = null;
    _reclusterCamera = null;
    _duringMove = false;
    _lastAreaMargin = 1;
    _requestedReduced = false;
    _spider = null;
    _spiderTarget = null;
    _animatingCamera = false;
    _legsPublished = false;
    _reportedAgainst = null;
    _reported.clear();
    _polygonShown = false;
    _prefetched = null;
    _prefetchRun++;
    _host = null;
  }

  void update(MarkerClusterLayerOptions options) {
    _options = options;
    final host = _host;
    if (host == null) return;
    _listenToMapEvents(host);
    if (host.isReady) _recluster(host.camera);
  }

  void dispose() {
    _disposed = true;
    _mapEvents?.cancel();
    _throttle?.cancel();
    _cancelFill();
    _legsTimer?.cancel();
    _polygonTimer?.cancel();
    _publisher.dispose();
  }

  void _onLive() {
    final host = _host;
    if (host == null || _options == null) return;
    _duringMove = true;
    final camera = host.liveCamera.value;
    final spider = _spider;
    if (spider != null && (camera.zoom - spider.zoom).abs() > _zoomTolerance) _closeSpider();
    _followZoom(camera);
    final level = _liveLevel(camera);
    if (level != _requestedLevel || _spider?.clusterId != _requestedSpider) {
      _recluster(camera, level: level);
    } else if (_movedFar(camera)) {
      _throttledRecluster();
    }
  }

  void _onIdle() {
    final host = _host;
    final camera = host?.idleCamera.value;
    if (host == null || camera == null || _options == null) return;
    _duringMove = false;
    _lastLive = null;
    _zoomSpeed = 0;
    _aheadLevel = null;
    // The fill of a level change still to come clusters the full margin around the camera of its time.
    final fillComing = _fillPending && _levelOf(camera) == _requestedLevel;
    // A gesture clustered a reduced area: settle on the full margin again.
    if (!fillComing && (!_coversAlready(camera) || _lastAreaMargin < 1)) _recluster(camera);
    _prefetchNeighbours(camera);
    final target = _spiderTarget;
    _spiderTarget = null;
    if (target != null && target.reachedBy(camera)) _spiderfy(target.clusterId, camera);
  }

  /// Whether the generation last made already shows what [camera] needs: the same tree, level and spider, nothing
  /// left out by the cap, and an area that still has a margin around [camera]'s view.
  bool _coversAlready(MapCamera camera) {
    final last = _reclusterCamera;
    return last != null &&
        !_capped &&
        identical(_index, _o.markers.isEmpty ? null : _ensureIndex(camera)) &&
        _levelOf(camera) == _requestedLevel &&
        _spider?.clusterId == _requestedSpider &&
        last.rotation == camera.rotation &&
        !_movedFar(camera);
  }

  /// Map taps close the spider; long presses do not (the layer hit tester would see both).
  void _listenToMapEvents(MapLayerHost host) {
    final controller = host.controller;
    if (identical(controller, _listenedController)) return;
    _mapEvents?.cancel();
    _listenedController = controller;
    _mapEvents = controller.mapEventStream.listen((event) {
      if (event is! MapEventTap) return;
      _spiderTarget = null;
      final host = _host;
      if (_spider == null || host == null || _disposed) return;
      _closeSpider();
      _recluster(host.camera);
    });
  }

  int _levelOf(MapCamera camera) => math.max(clusterLevel(camera.zoom), _index?.config.minZoom ?? 1);

  /// The level to show during a gesture or an animation: [_levelOf], unless the zoom is still within
  /// [levelHysteresis] of the boundary of the level on the map.
  int _liveLevel(MapCamera camera) {
    final level = _levelOf(camera);
    final current = _requestedLevel;
    if (current == null || level == current) return level;
    final zoom = camera.zoom;
    final held = level > current ? zoom <= current + levelHysteresis : zoom >= current - 1 - levelHysteresis;
    return held ? current : level;
  }

  bool _movedFar(MapCamera camera) {
    final last = _reclusterCamera;
    return last == null || last.nonRotatedSize != camera.nonRotatedSize || _movedFarFrom(last, camera);
  }

  static bool _movedFarFrom(MapCamera last, MapCamera camera) {
    final delta = camera.projectAtZoom(camera.center) - camera.projectAtZoom(last.center);
    final size = camera.nonRotatedSize;
    return delta.dx.abs() > size.width * _moveThreshold || delta.dy.abs() > size.height * _moveThreshold;
  }

  void _throttledRecluster() {
    if (_throttle?.isActive ?? false) return;
    void recluster() {
      final camera = _host!.liveCamera.value;
      _recluster(camera, level: _liveLevel(camera));
    }

    final wait = _moveThrottle - _sinceRecluster.elapsed;
    if (wait <= Duration.zero) {
      recluster();
      return;
    }
    _throttle = Timer(wait, () {
      if (!_disposed && _host != null) recluster();
    });
  }

  /// The cluster tree of the current markers. Kept when the markers have the same keys and points as the ones it was
  /// built from (a parent rebuilding them, for example), built again otherwise.
  ClusterIndex? _ensureIndex(MapCamera camera) {
    final o = _o;
    final config = ClusterConfig(
      minZoom: camera.minZoom?.ceil() ?? 1,
      maxZoom: camera.maxZoom?.floor() ?? 20,
      maxClusterRadius: o.maxClusterRadius,
      disableClusteringAtZoom: o.disableClusteringAtZoom,
      alignment: o.alignment,
      size: o.size,
    );
    final markers = o.markers;
    final index = _index;
    if (index != null && config == index.config && index.adopt(markers)) return index;
    // Ids only depend on the markers' keys and the configuration, so what is on the map, the spider and the
    // transitions in progress carry over to the new index.
    final rebuilt = markers.isEmpty
        ? null
        : ClusterIndex.build(
            markers: markers,
            config: config,
            computeSize: o.computeSize,
            markerId: (marker, index) => markerId(marker.key, index),
            clusterIdPrefix: '$layerId/c',
          );
    _spider = _spider?.within(rebuilt);
    return _index = rebuilt;
  }

  /// Publishes what [camera] shows at [level] (the camera's own level by default). A [fill] completes the area of a
  /// level change out of sight: its icons wait behind those of the screen.
  void _recluster(MapCamera camera, {int? level, bool fill = false}) {
    final host = _host;
    // A map without a size shows nothing: keep what is published until it has one.
    if (host == null || _disposed || camera.nonRotatedSize.isEmpty) return;
    _throttle?.cancel();
    _cancelFill();
    final startedAt = Timeline.now;
    final index = _ensureIndex(camera);
    final o = _o;
    final shown = level ?? _levelOf(camera);
    final levelChanged = _requestedLevel != null && shown != _requestedLevel;
    // A level change publishes the screen first, animated, and the elements that stay on the map out of sight, then
    // fills the rest of the area without animation once the animation is over (_scheduleFill): the platforms move
    // every marker of an animated update on every frame, and add markers on that same main thread. A recluster that
    // supersedes such a generation still waiting for its icons takes its place, reduced too.
    final reduced =
        (levelChanged && o.animationsOptions.zoom > Duration.zero) || (_publisher.hasPending && _requestedReduced);
    // While the camera moves, cluster less than the full margin around the viewport: half a viewport still covers a
    // pan until the recluster at _moveThreshold, and the settled camera (see _onIdle) restores the full margin.
    final margin = reduced ? _reducedMargin : (_duringMove ? _moveMargin : 1.0);
    _lastAreaMargin = margin;
    final areas = _areas(camera, margin: margin);
    var elements = index == null
        ? const <MarkerOrClusterNode>[]
        : [for (final area in areas) ...index.visible(shown, area)];
    final budget = math.max(0, maxPublished - (_spider?.positions.length ?? 0));
    _capped = elements.length > budget;
    if (_capped) elements = _onScreenFirst(camera, elements, budget);

    var spider = _spider;
    if (spider != null && (spider.level != shown || !elements.any((e) => identical(e, spider!.cluster)))) {
      _closeSpider();
      spider = null;
    }

    final specs = <MarkerSpec>[];
    for (final element in elements) {
      final id = index!.idOf(element);
      if (element is MarkerNode) {
        specs.add(_markerSpec(element, id, element.point));
      } else if (element is MarkerClusterNode) {
        if (identical(element, spider?.cluster)) {
          specs.add(_clusterSpec(element, id: id, faded: true));
          for (final leaf in element.markers) {
            final leafId = index.idOf(leaf);
            specs.add(_markerSpec(leaf, leafId, spider!.positions[leafId]!, zIndex: 0.6));
          }
        } else {
          specs.add(_clusterSpec(element, id: id));
        }
      }
    }

    if (reduced) {
      final ids = {for (final spec in specs) spec.id};
      for (final spec in _publisher.published) {
        if (!ids.contains(spec.id) && !areas.any((area) => area.contains(spec.position))) specs.add(spec);
      }
    }

    final spiderChanged = spider?.clusterId != _requestedSpider;
    var duration = levelChanged
        ? _levelChangeDuration(o.animationsOptions.zoom)
        : spiderChanged
        ? o.animationsOptions.spiderfy
        : null;
    if (duration == null && _publisher.hasPending) duration = _pendingDuration;
    if (duration == Duration.zero) duration = null;
    final now = _clock.elapsed;
    final published = _publisher.published;
    // A pan (duration null) without onMarkersClustered uses no plan: no transition to build, nothing to report.
    final wantsPlan = duration != null || o.onMarkersClustered != null;
    final plan = index == null || !wantsPlan ? null : _planner.plan(index, published, specs, now);
    final transition = duration == null || plan == null
        ? null
        : MarkerTransition(
            duration: duration,
            appearFrom: _shortGlides(camera, plan.appearFrom, specs),
            disappearTo: plan.disappearTo,
            animatedIds: reduced ? _animatedIds(camera, published, specs, plan) : null,
          );
    if (plan != null) _planner.track(published, specs, transition, now);

    _requestedLevel = shown;
    _requestedSpider = spider?.clusterId;
    _reclusterCamera = camera;
    _sinceRecluster
      ..reset()
      ..start();
    _pendingDuration = duration;
    _requestedReduced = reduced;
    _fillPending = reduced;
    final legStyle = o.spiderLegs;
    final legs = spider != null && spider.legs && legStyle != null ? spider.legsWith(legStyle) : null;
    _publisher.publish(
      host,
      specs,
      onTap: index == null ? null : (id) => _onTap(index, id),
      transition: transition,
      // Legs are cleared until a generation without them was applied: one superseded while waiting for its icons
      // would leave them on the map.
      polylines: legs ?? (_legsPublished ? const [] : null),
      onApplied: reduced ? () => _scheduleFill(duration ?? Duration.zero) : null,
      priority: fill ? IconPriority.background : IconPriority.visible,
    );
    _legsPublished = legs != null || (_legsPublished && _publisher.hasPending);
    if (!_publisher.hasPending) _pendingDuration = null;
    if (plan != null) _reportClustered(index!, published, plan.clustered);
    if (!kReleaseMode) {
      final micros = Timeline.now - startedAt;
      final distance = _screenDistance(camera);
      Timeline.instantSync(
        'ClusterEngine.recluster',
        arguments: {
          'layer': layerId,
          'level': shown,
          'levelChanged': levelChanged,
          'spiderChanged': spiderChanged,
          'duringMove': _duringMove,
          'margin': margin,
          'elements': elements.length,
          'onScreen': elements.where((e) => distance(e).$1 == 0).length,
          'specs': specs.length,
          'capped': _capped,
          'transition': transition != null,
          'reduced': reduced,
          'animatedIds': transition?.animatedIds?.length ?? -1,
          'appearFrom': transition?.appearFrom.length ?? 0,
          'disappearTo': transition?.disappearTo.length ?? 0,
          'micros': micros,
        },
      );
    }
  }

  /// Fills the area around the camera once the animation of a reduced generation, now on the map, is over.
  void _scheduleFill(Duration after) {
    _fillTimer?.cancel();
    _fillTimer = Timer(after, () {
      _fillTimer = null;
      final host = _host;
      if (!_fillPending || host == null || _disposed) return;
      final camera = _duringMove ? host.liveCamera.value : (host.idleCamera.value ?? host.liveCamera.value);
      _recluster(camera, level: _requestedLevel, fill: true);
    });
  }

  void _cancelFill() {
    _fillTimer?.cancel();
    _fillTimer = null;
    _fillPending = false;
  }

  /// The ids [next] adds, moves or removes from [published] whose start or end shows (within [_animatedMargin] of the
  /// screen), at most [maxAnimated], the nearest to the center first.
  Set<String> _animatedIds(MapCamera camera, List<MarkerSpec> published, List<MarkerSpec> next, TransitionPlan plan) {
    final score = _screenScore(camera, margin: _animatedMargin);
    final before = {for (final spec in published) spec.id: spec.position};
    final candidates = <(String, double)>[];
    void consider(String id, LatLng start, LatLng end) {
      final (outStart, centerStart) = score(start);
      final (outEnd, centerEnd) = score(end);
      if (outStart > 0 && outEnd > 0) return;
      candidates.add((id, math.min(centerStart, centerEnd)));
    }

    final after = <String>{};
    for (final spec in next) {
      after.add(spec.id);
      final from = before[spec.id];
      if (from == null) {
        consider(spec.id, plan.appearFrom[spec.id] ?? spec.position, spec.position);
      } else if (from != spec.position) {
        consider(spec.id, from, spec.position);
      }
    }
    for (final MapEntry(key: id, value: from) in before.entries) {
      if (!after.contains(id)) consider(id, from, plan.disappearTo[id] ?? from);
    }
    if (candidates.length > maxAnimated) {
      _selectBest(candidates, maxAnimated, (a, b) => a.$2.compareTo(b.$2));
      candidates.length = maxAnimated;
    }
    return {for (final (id, _) in candidates) id};
  }

  /// Calls `onMarkersClustered` once per marker joining a cluster, although a generation still waiting for its icons
  /// is computed again from the same markers on the map.
  void _reportClustered(ClusterIndex index, List<MarkerSpec> published, Map<String, List<String>> clustered) {
    if (!identical(published, _reportedAgainst)) {
      _reportedAgainst = published;
      _reported.clear();
    }
    final onMarkersClustered = _o.onMarkersClustered;
    if (onMarkersClustered == null) return;
    for (final ids in clustered.values) {
      final markers = [
        for (final id in ids)
          if (_reported.add(id)) (index.nodes[id]! as MarkerNode).marker,
      ];
      if (markers.isNotEmpty) onMarkersClustered(markers);
    }
  }

  /// The viewport grown by [margin] viewports on each side (one by default, so that panning never reveals an area
  /// without markers). Native maps repeat the world: beyond the antimeridian the area continues on the other side.
  static List<LatLngBounds> _areas(MapCamera camera, {double margin = 1}) {
    final size = camera.nonRotatedSize;
    if (size.isEmpty) return const [];
    final w = size.width;
    final h = size.height;
    final low = Offset(-margin * w, -margin * h);
    final high = Offset((1 + margin) * w, (1 + margin) * h);
    final corners = [
      for (final corner in [low, Offset(high.dx, low.dy), Offset(low.dx, high.dy), high])
        camera.screenOffsetToLatLng(corner),
    ];
    // The corners' longitudes continue across the antimeridian (the camera unrolls the world), so the span is
    // taken directly instead of through `LatLngBounds.fromPoints`, which rejects longitudes beyond ±180.
    final north = math.min(corners.map((c) => c.latitude).reduce(math.max), 90.0);
    final south = math.max(corners.map((c) => c.latitude).reduce(math.min), -90.0);
    final west = corners.map((c) => c.longitude).reduce(math.min);
    final east = corners.map((c) => c.longitude).reduce(math.max);
    LatLngBounds part(double west, double east) =>
        LatLngBounds.unsafe(north: north, south: south, east: east, west: west);
    if (east - west >= 360) return [part(-180, 180)];
    return [
      if (math.min(east, 180) > math.max(west, -180)) part(math.max(west, -180), math.min(east, 180)),
      if (west < -180) part(west + 360, 180),
      if (east > 180) part(-180, east - 360),
    ];
  }

  /// How far a node is outside [camera]'s (rotated) viewport, then how far from its center, both squared in screen
  /// pixels; longitudes are measured the short way round.
  static (double, double) Function(MarkerOrClusterNode node) _screenDistance(MapCamera camera) {
    final score = _screenScore(camera);
    return (node) => score(node.position);
  }

  /// [glides] (object id → where it glides from) without the glides longer than [_maxGlide] on [camera]'s screen to
  /// the object's position in [ends].
  static Map<String, LatLng> _shortGlides(MapCamera camera, Map<String, LatLng> glides, List<MarkerSpec> ends) {
    if (glides.isEmpty) return glides;
    final world = camera.projectAtZoom(const LatLng(0, 180)).dx - camera.projectAtZoom(const LatLng(0, -180)).dx;
    final limit = camera.nonRotatedSize.shortestSide * _maxGlide;
    final positions = {for (final spec in ends) spec.id: spec.position};
    bool short(LatLng a, LatLng b) {
      final offset = camera.projectAtZoom(a) - camera.projectAtZoom(b);
      var dx = offset.dx % world;
      if (dx > world / 2) dx -= world;
      return Offset(dx, offset.dy).distance <= limit;
    }

    return {
      for (final MapEntry(key: id, value: other) in glides.entries)
        if (positions[id] case final end? when short(other, end)) id: other,
    };
  }

  /// [_screenDistance] of a position, outside the viewport grown by [margin] viewports per side.
  static (double, double) Function(LatLng position) _screenScore(MapCamera camera, {double margin = 0}) {
    final center = camera.projectAtZoom(camera.center);
    final world = camera.projectAtZoom(const LatLng(0, 180)).dx - camera.projectAtZoom(const LatLng(0, -180)).dx;
    final halfWidth = camera.nonRotatedSize.width * (0.5 + margin);
    final halfHeight = camera.nonRotatedSize.height * (0.5 + margin);
    final rad = camera.rotationRad;
    return (position) {
      final offset = camera.projectAtZoom(position) - center;
      var dx = offset.dx % world;
      if (dx > world / 2) dx -= world;
      final screen = rotatePoint(Offset(dx, offset.dy), rad);
      final outX = math.max(screen.dx.abs() - halfWidth, 0.0);
      final outY = math.max(screen.dy.abs() - halfHeight, 0.0);
      return (outX * outX + outY * outY, screen.distanceSquared);
    };
  }

  /// The [budget] elements to publish out of too many: those on screen first, then the nearest to the screen.
  /// Only the best [budget] are selected (average O(n), not a full O(n log n) sort), then sorted among themselves.
  List<MarkerOrClusterNode> _onScreenFirst(MapCamera camera, List<MarkerOrClusterNode> elements, int budget) {
    final distance = _screenDistance(camera);
    final scored = [for (final e in elements) (e, distance(e))];
    _selectBest(scored, budget, _compareScored);
    assert(() {
      if (!_warnedCap && budget < scored.length && scored[budget].$2.$1 == 0) {
        _warnedCap = true;
        debugPrint(
          'MarkerClusterLayerWidget: more than $budget markers and clusters on screen; those farthest from the '
          'center are not shown. Cluster more (maxClusterRadius, disableClusteringAtZoom).',
        );
      }
      return true;
    }());
    final best = scored.sublist(0, budget)..sort(_compareScored);
    return [for (final (e, _) in best) e];
  }

  static int _compareScored((MarkerOrClusterNode, (double, double)) a, (MarkerOrClusterNode, (double, double)) b) {
    final outside = a.$2.$1.compareTo(b.$2.$1);
    return outside != 0 ? outside : a.$2.$2.compareTo(b.$2.$2);
  }

  /// Puts the [count] smallest records of [list] (by [compare]) in its first [count] slots; quickselect, O(n) on
  /// average, unordered.
  static void _selectBest<T>(List<T> list, int count, int Function(T a, T b) compare) {
    var lo = 0;
    var hi = list.length - 1;
    while (lo < hi) {
      final pivot = list[lo + (hi - lo) ~/ 2];
      var i = lo;
      var j = hi;
      while (i <= j) {
        while (compare(list[i], pivot) < 0) {
          i++;
        }
        while (compare(list[j], pivot) > 0) {
          j--;
        }
        if (i <= j) {
          final tmp = list[i];
          list[i] = list[j];
          list[j] = tmp;
          i++;
          j--;
        }
      }
      if (j >= count - 1) {
        hi = j;
      } else {
        lo = i;
      }
    }
  }

  MarkerSpec _markerSpec(MarkerNode node, String id, LatLng position, {double zIndex = 0}) => MarkerSpec(
    id: id,
    position: position,
    iconKey: node.marker.effectiveIconKey,
    child: node.marker.child,
    size: Size(node.width, node.height),
    alignment: node.alignment ?? Alignment.center,
    rotate: node.rotate == true || _o.rotate == true,
    zIndex: zIndex,
    tappable: node.tappable,
    nativeParams: node.nativeParams,
  );

  /// The marker of [cluster] (with an empty [id] when only its icon is needed).
  MarkerSpec _clusterSpec(MarkerClusterNode cluster, {String id = '', bool faded = false}) {
    final o = _o;
    final markers = cluster.mapMarkers;
    final size = cluster.size();
    var look = _looks[markers];
    if (look == null || !identical(look.options, o)) _looks[markers] = look = _ClusterLook(o, markers, size);
    // A spiderfied cluster stays under its markers, almost faded out like flutter_map_marker_cluster's.
    Widget fade(Widget child) => faded ? Opacity(opacity: 0.3, child: child) : child;
    final placeholder = look.placeholder;
    return MarkerSpec(
      id: id,
      position: cluster.position,
      iconKey: (faded ? #spiderfied : #cluster, layerId, look.key),
      child: fade(look.child),
      placeholder: placeholder == null
          ? null
          : MarkerPlaceholder(
              iconKey: (faded ? #spiderfiedPlaceholder : #clusterPlaceholder, layerId, placeholder.$1),
              child: fade(placeholder.$2),
            ),
      size: size,
      alignment: o.alignment ?? Alignment.center,
      rotate: o.rotate == true,
      zIndex: faded ? 0.5 : 0,
    );
  }

  /// Follows the zoom of a gesture or a camera animation: its speed shortens the level change animations (see
  /// [_levelChangeDuration]), and halfway to the next level in its direction the clusters on screen of that level are
  /// rasterised ahead.
  void _followZoom(MapCamera camera) {
    final now = _clock.elapsed;
    final last = _lastLive;
    _lastLive = (zoom: camera.zoom, at: now);
    if (last == null) return;
    final delta = camera.zoom - last.zoom;
    final seconds = (now - last.at).inMicroseconds / 1e6;
    if (seconds > 0) _zoomSpeed = (_zoomSpeed + delta.abs() / seconds) / 2;
    if (delta == 0) return;
    final level = _levelOf(camera);
    final progress = delta > 0 ? camera.zoom - (level - 1) : level - camera.zoom;
    final target = delta > 0 ? level + 1 : level - 1;
    if (progress < 0.5 || target == _aheadLevel || target < (_index?.config.minZoom ?? 1)) return;
    _aheadLevel = target;
    _prefetchLevels(camera, [target]);
  }

  /// A fast zoom crosses a level every 1 / speed seconds: each level change animation is shortened to most of that
  /// time, so that it is seen before the next one replaces it, and never below [_minLevelAnimation]. Past
  /// [_maxAnimatedZoomSpeed] the levels change at once.
  Duration _levelChangeDuration(Duration base) {
    if (!_duringMove || _zoomSpeed <= 0) return base;
    if (_zoomSpeed > _maxAnimatedZoomSpeed) return Duration.zero;
    final perLevel = Duration(microseconds: (0.8e6 / _zoomSpeed).round());
    if (perLevel >= base) return base;
    final floor = base < _minLevelAnimation ? base : _minLevelAnimation;
    return perLevel < floor ? floor : perLevel;
  }

  /// Rasterises ahead the on-screen clusters of the levels around [camera]'s, nearest the center first and a few at
  /// a time, so a zoom step does not wait for them. A newer settled camera supersedes the run.
  void _prefetchNeighbours(MapCamera camera) {
    final host = _host;
    final index = _index;
    if (host == null || index == null || camera.nonRotatedSize.isEmpty) return;
    final level = _levelOf(camera);
    final previous = _prefetched;
    if (previous != null &&
        identical(previous.index, index) &&
        previous.level == level &&
        previous.iconEpoch == host.icons.epoch &&
        previous.camera.nonRotatedSize == camera.nonRotatedSize &&
        previous.camera.rotation == camera.rotation &&
        !_movedFarFrom(previous.camera, camera)) {
      return;
    }
    _prefetched = (index: index, level: level, camera: camera, iconEpoch: host.icons.epoch);
    _prefetchLevels(camera, [level - 1, level + 1]);
  }

  /// Rasterises ahead the icons of the on-screen elements of [levels], nearest the center first and a few at a time; a
  /// newer run supersedes this one. Markers count once per icon key: they have no placeholder, so a missing marker
  /// icon holds its generation back, but many markers usually share a few icons.
  void _prefetchLevels(MapCamera camera, List<int> levels) {
    final host = _host;
    final index = _index;
    if (host == null || index == null || camera.nonRotatedSize.isEmpty) return;
    final distance = _screenDistance(camera);
    final elements = <(MarkerOrClusterNode, double)>[];
    for (final neighbour in levels) {
      if (neighbour < index.config.minZoom) continue;
      for (final area in _areas(camera, margin: 0)) {
        for (final element in index.visible(neighbour, area)) {
          elements.add((element, distance(element).$2));
        }
      }
    }
    elements.sort((a, b) => a.$2.compareTo(b.$2));
    final markerIcons = <Object>{};
    final specs = <MarkerSpec>[];
    for (final (element, _) in elements) {
      if (specs.length == _prefetchLimit) break;
      switch (element) {
        case MarkerClusterNode():
          specs.add(_clusterSpec(element));
        case MarkerNode() when markerIcons.add(element.marker.effectiveIconKey):
          specs.add(_markerSpec(element, '', element.point));
        case MarkerNode():
      }
    }
    final run = ++_prefetchRun;
    final publisher = _publisher;
    unawaited(() async {
      for (var i = 0; i < specs.length; i += _prefetchConcurrency) {
        if (_disposed || run != _prefetchRun || !identical(publisher, _publisher)) return;
        await publisher.prepare(host, specs.sublist(i, math.min(i + _prefetchConcurrency, specs.length)));
      }
    }());
  }

  /// A tap on a marker of the generation built from [index]: ids are resolved against the tree that generation came
  /// from, which may not be the newest one yet.
  void _onTap(ClusterIndex index, String id) {
    final node = index.nodes[id];
    if (node is MarkerNode) {
      _onMarkerTap(node.marker);
    } else if (node is MarkerClusterNode) {
      _onClusterTap(index, node);
    }
  }

  void _onMarkerTap(Marker marker) {
    final host = _host;
    if (_animatingCamera || host == null) return;
    final o = _o;
    if (!o.markerChildBehavior) o.onMarkerTap?.call(marker);
    marker.onTap?.call();
    if (o.markerChildBehavior || !o.centerMarkerOnClick) return;
    _animate(
      host,
      host.controller.animateTo(
        dest: marker.point,
        duration: o.animationsOptions.centerMarker,
        curve: o.animationsOptions.centerMarkerCurves,
      ),
    );
  }

  void _onClusterTap(ClusterIndex index, MarkerClusterNode cluster) {
    final host = _host;
    if (_animatingCamera || host == null) return;
    final o = _o;
    final clusterId = index.idOf(cluster);
    _spiderTarget = null;
    o.onClusterTap?.call(cluster);
    final camera = host.camera;
    final isSpiderfied = _spider?.clusterId == clusterId;

    if (!o.zoomToBoundsOnClick) {
      if (!o.spiderfyCluster) return;
      _closeSpider();
      if (isSpiderfied) {
        _recluster(camera);
      } else {
        _spiderfy(clusterId, camera);
      }
      return;
    }

    final level = _levelOf(camera);
    final fit = fitBounds(
      camera,
      cluster.bounds,
      padding: o.padding,
      maxZoom: o.maxZoom,
      forceIntegerZoomLevel: o.forceIntegerZoomLevel,
    );
    final first = cluster.markers.first;
    // flutter_map_marker_cluster's rule, plus markers that share one point: zooming can never separate those.
    final cannotDivide =
        cluster.markers.every((m) => m.parent!.zoom == index.config.maxZoom && identical(m.parent, first.parent)) ||
        cluster.markers.every((m) => m.point == first.point) ||
        (fit.zoom == level && level == o.maxZoom);

    if (cannotDivide && _spider != null) {
      _closeSpider();
      if (isSpiderfied) {
        _recluster(camera);
        return;
      }
    }
    if (!cannotDivide && fit.zoom > level) _showPolygon(cluster);

    final dest = cannotDivide
        ? fitBounds(camera, cluster.bounds, padding: o.padding, zoom: camera.zoom)
        : (center: fit.center, zoom: fit.zoom);
    final alreadyFit = _same(dest.center, camera.center) && (dest.zoom - camera.zoom).abs() < 1e-9;
    if (alreadyFit) {
      if (cannotDivide && o.spiderfyCluster) {
        _spiderfy(clusterId, camera);
      } else {
        _recluster(camera);
      }
      return;
    }
    if (cannotDivide) _recluster(camera);
    _animate(
      host,
      host.controller.animateTo(
        dest: dest.center,
        zoom: dest.zoom,
        duration: o.animationsOptions.fitBound,
        curve: o.animationsOptions.fitBoundCurves,
      ),
      then: () {
        _hidePolygonLater();
        if (!cannotDivide || !_o.spiderfyCluster) return;
        // The platform may report the final camera after the move completes: the spider opens on the idle camera
        // that reached the target, and not at all when the user took the camera elsewhere.
        final target = SpiderTarget(clusterId, dest.center, dest.zoom);
        final idle = host.idleCamera.value;
        if (idle != null && target.reachedBy(idle)) {
          _spiderfy(clusterId, idle);
        } else {
          _spiderTarget = target;
        }
      },
    );
  }

  /// Ignores taps while the camera moves for one; [then] runs once it stopped, if the layer is still on [host].
  void _animate(MapLayerHost host, Future<void> animation, {VoidCallback? then}) {
    _animatingCamera = true;
    unawaited(
      animation.catchError((Object _) {}).whenComplete(() {
        if (_disposed || !identical(_host, host)) return;
        _animatingCamera = false;
        then?.call();
      }),
    );
  }

  /// Opens the spider of the cluster [clusterId] of the newest tree, if it still has one.
  void _spiderfy(String clusterId, MapCamera camera) {
    final index = _index;
    final cluster = index?.nodes[clusterId];
    if (index == null || cluster is! MarkerClusterNode) return;
    _spider = Spider.open(index: index, cluster: cluster, level: _levelOf(camera), camera: camera, options: _o);
    _recluster(camera);
    _legsTimer?.cancel();
    _legsTimer = Timer(_o.animationsOptions.spiderfy, () {
      final spider = _spider;
      final host = _host;
      if (_disposed || host == null || spider == null || spider.clusterId != clusterId) return;
      spider.legs = true;
      _recluster(host.camera);
    });
  }

  void _closeSpider() {
    if (_spider == null) return;
    _spider = null;
    _legsTimer?.cancel();
  }

  void _showPolygon(MarkerClusterNode cluster) {
    final host = _host;
    final o = _o;
    if (host == null || !o.showPolygon) return;
    final hull = QuickHull.getConvexHull([for (final marker in cluster.markers) marker.point]);
    if (hull.length < 3) return;
    final style = o.polygonOptions;
    _polygonTimer?.cancel();
    _polygonShown = true;
    host.registry.setPolygons(layerId, [
      PlatformPolygon(
        id: '$layerId/hull',
        points: hull,
        fillColor: style.color,
        strokeColor: style.borderColor,
        strokeWidth: style.borderStrokeWidth,
        zIndex: host.registry.shapeZIndexOf(layerId, 0, 1),
      ),
    ]);
  }

  void _hidePolygonLater() {
    if (!_polygonShown) return;
    _polygonTimer?.cancel();
    _polygonTimer = Timer(_o.animationsOptions.zoom, () {
      _polygonShown = false;
      _host?.registry.setPolygons(layerId, const []);
    });
  }

  static bool _same(LatLng a, LatLng b) =>
      (a.latitude - b.latitude).abs() < 1e-9 && (a.longitude - b.longitude).abs() < 1e-9;
}

/// The icon key and widget of one cluster, and of its placeholder, kept on its marker list, which the tree replaces
/// when the cluster changes: a recluster that finds the same clusters does not call
/// `clusterIconKey` again. New options do: their callbacks may read a state that changed.
class _ClusterLook {
  final MarkerClusterLayerOptions options;
  final Object key;
  final Widget child;
  final (Object, Widget)? placeholder;

  _ClusterLook(this.options, List<Marker> markers, Size size)
    : key = options.clusterIconKey?.call(markers) ?? markers.length,
      child = Builder(builder: (context) => options.builder(context, markers)),
      placeholder = switch (options.placeholderBuilder) {
        null => null,
        final build => (
          options.placeholderKey?.call(markers) ?? size,
          Builder(builder: (context) => build(context, markers)),
        ),
      };
}
