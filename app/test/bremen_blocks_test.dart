import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wanderlust/blocks/block_controller.dart';
import 'package:wanderlust/blocks/block_geometry.dart';
import 'package:wanderlust/coverage/coverage_controller.dart';
import 'package:wanderlust/recording/walk_store.dart';
import 'package:wanderlust/maps/active_maps.dart';
import 'package:wanderlust/data/area_network.dart';
import 'block_controller_test.dart' show BlockTestCoverage;

// Public street junctions from the Bremen fixture, independent of the block
// finder's output. The two loops share the northern section of Sielwall.
const sielwallNorth = Offset(8.8232417, 53.0729645);
const bernhardEast = Offset(8.8234091, 53.0723783);
const east = Offset(8.82405, 53.0723);
const west = Offset(8.8228, 53.07255);
const control = Offset(8.82295, 53.07214);

String neighborhood() {
  final data =
      jsonDecode(
            File('assets/geo/bremen-center.streets.geojson').readAsStringSync(),
          )
          as Map;
  const bounds = Rect.fromLTRB(8.82, 53.069, 8.828, 53.075);
  data['bbox'] = [bounds.left, bounds.top, bounds.right, bounds.bottom];
  (data['features'] as List).retainWhere(
    (feature) => (feature['geometry']['coordinates'] as List).every(
      (p) => bounds.contains(
        Offset((p[0] as num).toDouble(), (p[1] as num).toDouble()),
      ),
    ),
  );
  return jsonEncode(data);
}

// A newer download treats the second vertex on northern Sielwall as a
// junction. Both snapshots describe the same road between the same OSM nodes.
String revisedSielwall(String source) {
  final data = jsonDecode(source) as Map<String, dynamic>;
  final original = (data['features'] as List).firstWhere(
    (f) => f['id'] == 3564155208112476,
  );
  final coordinates = original['geometry']['coordinates'] as List;
  final properties = original['properties'] as Map<String, dynamic>;
  Map<String, dynamic> part(int id, int from, int to, List<dynamic> points) => {
    ...original as Map<String, dynamic>,
    'id': id,
    'properties': {...properties, 'from_node': from, 'to_node': to},
    'geometry': {'type': 'LineString', 'coordinates': points},
  };
  data['features'] = [
    part(4490515033109328, 30992733, 2573585283, coordinates.take(2).toList()),
    part(3363622607304198, 2573585283, 218706553, coordinates.sublist(1)),
  ];
  data['wanderlust_network']['network_version'] = 'revised-sielwall';
  data['wanderlust_network']['osm_base'] = '2026-11-30T00:00:00Z';
  return jsonEncode(data);
}

Future<void> saveWalk(
  SqliteWalkStore store,
  List<Offset> route,
  DateTime start,
) async {
  final id = await store.begin(start);
  var sequence = 0;
  Future<void> append(Offset p) async {
    final time = start.add(Duration(seconds: sequence * 3));
    await store.append(
      id,
      sequence++,
      Position(
        longitude: p.dx,
        latitude: p.dy,
        timestamp: time,
        accuracy: 3,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: -1,
        headingAccuracy: 0,
        speed: 1.4,
        speedAccuracy: 0,
      ),
    );
  }

  await append(route.first);
  for (var i = 1; i < route.length; i++) {
    final a = route[i - 1], b = route[i];
    final steps = (metres(a, b) / 4).ceil();
    for (var j = 1; j <= steps; j++) {
      await append(Offset.lerp(a, b, j / steps)!);
    }
  }
  await store.finish(
    id,
    start.add(Duration(seconds: sequence * 3)),
    'completed',
  );
}

void main() {
  sqfliteFfiInit();
  test(
    'Bremen tap targets follow individual street perimeters before any journeys',
    () async {
      final map = AreaNetwork.parse(neighborhood());
      final coverage = BlockTestCoverage()..change(maps: [map]);
      final blocks = BlockController(coverage)..setEnabled(true);
      try {
        await blocks.settled;
        final streets = {for (final edge in map.edges) edge.id: edge.name};
        for (final entry in {
          east: {
            'Vor dem Steintor',
            'Sielwall',
            'Im Krummen Arm',
            'Linienstraße',
          },
          west: {
            'Bernhardstraße',
            'Sielwall',
            'Ostertorsteinweg',
            'Schildstraße',
          },
          control: {
            'Schildstraße',
            'Luisenstraße',
            'Sielwall',
            'Bernhardstraße',
          },
        }.entries) {
          final block = blocks.hit(entry.key)!;
          expect(
            block.boundary.map((b) => streets[b.evidence.keys.first]).toSet(),
            entry.value,
          );
          expect(
            blocks.saved[block.id]!.remaining,
            closeTo(block.perimeter, 0.01),
          );
        }
      } finally {
        blocks.dispose();
        coverage.dispose();
      }
    },
  );
  test(
    'saved walks on both sides of Sielwall complete the individual blocks across restart',
    () async {
      final dir = await Directory.systemTemp.createTemp('bremen-blocks');
      final source = neighborhood();
      final path = '${dir.path}/walks.db';
      late SqliteWalkStore store;
      late CoverageController coverage;
      late BlockController blocks;
      late ActiveMaps maps;
      Future<void> open() async {
        store = SqliteWalkStore(
          factory: databaseFactoryFfi,
          databasePath: path,
        );
        if ((await store.listAreas()).isEmpty) await store.saveArea(source);
        maps = ActiveMaps(store);
        maps.view(const Rect.fromLTRB(8.821, 53.071, 8.826, 53.074));
        await maps.settled;
        expect(maps.networks, isNotEmpty);
        coverage = CoverageController(
          store: store,
          loadNetwork: () async => maps.anchor,
          loadActiveNetworks: () async => maps.networks,
          loadWalk: store.loadWalk,
        );
        blocks = BlockController(coverage, cache: store)..setEnabled(true);
        await coverage.synchronize(await store.listSaved());
        await blocks.settled;
        expect(coverage.error, isNull);
        expect(blocks.error, isNull);
      }

      Future<void> close() async {
        blocks.dispose();
        coverage.dispose();
        await coverage.settled;
        maps.dispose();
        await store.close();
      }

      void check(Set<Offset> complete) {
        for (final tap in [east, west, control]) {
          final block = blocks.hit(tap)!;
          final progress = blocks.saved[block.id]!;
          expect(
            progress.complete,
            complete.contains(tap),
            reason:
                '${tap.dx}: ${progress.percentageLabel}, gap ${progress.gapLabel}',
          );
          expect(blocks.completedIds.contains(block.id), progress.complete);
          expect(blocks.live[block.id]!.complete, progress.complete);
        }
        expect(blocks.completed, complete.length);
      }

      await open();
      try {
        check({});
        final start = DateTime.utc(2026, 1, 1, 9);
        await saveWalk(store, const [
          bernhardEast,
          Offset(8.8223809, 53.0722473),
          Offset(8.8221396, 53.0728423),
          sielwallNorth,
          Offset(8.824252, 53.0730411),
          Offset(8.8247197, 53.0713577),
          Offset(8.8238058, 53.0712272),
          bernhardEast,
        ], start);
        await coverage.synchronize(await store.listSaved());
        await blocks.settled;
        check({});
        for (final point in [east, west]) {
          final progress = blocks.saved[blocks.hit(point)!.id]!;
          expect(progress.covered, greaterThan(0));
          expect(progress.longestGap, greaterThan(20));
        }
        await saveWalk(store, const [
          bernhardEast,
          sielwallNorth,
        ], start.add(const Duration(hours: 1)));
        await coverage.synchronize(await store.listSaved());
        await blocks.settled;
        check({east, west});
        // Reopen with overlapping revisions and rematch the original journeys.
        await store.saveArea(revisedSielwall(source));
        await close();
        await open();
        check({east, west});
      } finally {
        await close();
        await dir.delete(recursive: true);
      }
    },
    skip: Platform.environment['WANDERLUST_NATIVE_TESTS'] != '1',
  );
}
