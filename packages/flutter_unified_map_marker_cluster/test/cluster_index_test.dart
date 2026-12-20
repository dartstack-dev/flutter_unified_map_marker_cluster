import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_unified_map/plugin_api.dart';
import 'package:flutter_unified_map_marker_cluster/flutter_unified_map_marker_cluster.dart';
import 'package:flutter_unified_map_marker_cluster/src/core/cluster_index.dart';

void main() {
  Marker marker(String name, LatLng point, {Widget child = const SizedBox()}) =>
      Marker(key: ValueKey(name), point: point, child: child);

  final points = {
    'p1': const LatLng(48.0, 2.0),
    'p2': const LatLng(48.0, 2.2),
    'q1': const LatLng(40.0, -3.0),
    'q2': const LatLng(40.0, -3.2),
  };

  ClusterIndex build(List<Marker> markers) => ClusterIndex.build(
    markers: markers,
    config: const ClusterConfig(
      minZoom: 1,
      maxZoom: 20,
      maxClusterRadius: 80,
      disableClusteringAtZoom: 20,
      alignment: null,
      size: Size(30, 30),
    ),
    markerId: (marker, i) => 'L/${(marker.key! as ValueKey<String>).value}',
    clusterIdPrefix: 'L/c',
  );

  final world = LatLngBounds.unsafe(north: 90, south: -90, east: 180, west: -180);

  test('adopting a list with one marker swapped refreshes only the clusters above it', () {
    final markers = [for (final MapEntry(:key, :value) in points.entries) marker(key, value)];
    final index = build(markers);
    final clusters = index.visible(8, world).whereType<MarkerClusterNode>().toList();
    expect(clusters, hasLength(2));
    final listsBefore = [for (final cluster in clusters) cluster.mapMarkers];
    final topBefore = index.top.mapMarkers;

    final swapped = marker('p1', points['p1']!, child: const Text('selected'));
    expect(index.adopt([swapped, ...markers.skip(1)]), isTrue);

    final (paris, madrid) = clusters.first.mapMarkers.any((m) => m.key == const ValueKey('p1')) ? (0, 1) : (1, 0);
    expect(clusters[paris].mapMarkers, isNot(same(listsBefore[paris])));
    expect(clusters[paris].mapMarkers, contains(same(swapped)));
    expect(clusters[madrid].mapMarkers, same(listsBefore[madrid]), reason: 'a cluster without the swapped marker');
    expect(index.top.mapMarkers, isNot(same(topBefore)));
    expect(index.top.mapMarkers, contains(same(swapped)));
    expect(clusters[paris].bounds, LatLngBounds.fromPoints([points['p1']!, points['p2']!]));
  });
}
