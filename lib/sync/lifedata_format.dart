/// The files MileageLog writes to Dropbox for the LifeData app.
///
/// Pure Dart (no Flutter), so it can be tested on its own. The format is
/// described for the LifeData side in docs/lifedata-sync.md; bump
/// [lifeDataSchemaVersion] there and here together for breaking changes.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../data/database.dart';
import '../domain/driving_stats.dart' show TripFacts;
import '../domain/places.dart';
import '../domain/road_match.dart' show RoadClass;
import '../domain/trip_stats.dart' show SpeedBand, maxAccuracyM;
import '../domain/trip_weather.dart' show weatherLabel;

const lifeDataSchemaVersion = 1;

/// Changes when what goes into a trip file changes, so every trip is sent
/// again after an update that adds fields.
const lifeDataWriterVersion = 1;

/// ISO 8601 local time with its UTC offset, e.g. 2026-12-13T08:12:05+13:00.
String isoLocal(DateTime d) {
  final l = d.toLocal();
  final off = l.timeZoneOffset;
  final sign = off.isNegative ? '-' : '+';
  final m = off.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${l.year.toString().padLeft(4, '0')}-${two(l.month)}-${two(l.day)}T${two(l.hour)}:${two(l.minute)}:${two(l.second)}'
      '$sign${two(m ~/ 60)}:${two(m % 60)}';
}

/// UTC to the second, e.g. 2026-12-12T19:12:05Z.
String isoUtc(DateTime d) {
  final s = d.toUtc().toIso8601String();
  return '${s.substring(0, 19)}Z';
}

double _r(double v, int digits) => double.parse(v.toStringAsFixed(digits));
double? _rn(double? v, int digits) => v == null ? null : _r(v, digits);

/// Short content hash used as a file's revision.
String contentHash(String s) => sha256.convert(utf8.encode(s)).toString().substring(0, 16);

/// Where a trip's file lives, relative to the sync folder.
String tripPath(Trip t) => 'trips/${t.startAt.toLocal().year}/${t.id}.json';
String tombstonePath(String id) => 'deleted/$id.json';

/// Trips that go to LifeData: finished recordings, not odometer-only
/// reports imported from the old app and not the one still recording.
bool syncableTrip(Trip t) => t.status == 'done' && t.endAt != null;

Map<String, Object?>? _place(Place? p) => p == null ? null : {'id': p.id, 'name': p.name};

Map<String, Object?> _point(TripPoint? p, DateTime at, List<Place> places, double? odometer) => {
      'time': isoLocal(at),
      'time_utc': isoUtc(at),
      'lat': p == null ? null : _r(p.lat, 6),
      'lon': p == null ? null : _r(p.lon, 6),
      'place': _place(p == null ? null : placeAt((lat: p.lat, lon: p.lon), places)),
      'odometer_km': _rn(odometer, 1),
    };

/// Everything about one trip, as written to `trips/<year>/<id>.json`.
/// [title] is what the app shows ("Home → Work" when the trip still has its
/// automatic name). Points are in time order.
Map<String, Object?> tripDocument({
  required Trip trip,
  required Vehicle? vehicle,
  required String title,
  required List<TripPoint> points,
  required List<TripStop> stops,
  required List<Place> places,
  List<Expense> expenses = const [],
  bool includeTrack = true,
}) {
  final good = [for (final p in points) if ((p.accuracyM ?? 0) <= maxAccuracyM) p];
  final f = TripFacts.fromJson(trip.startAt, trip.statsJson);
  final s = f?.stats, road = f?.road, w = f?.weather;
  final end = trip.endAt ?? (points.isEmpty ? trip.startAt : points.last.at);
  final km = s != null && s.distanceKm > 0 ? s.distanceKm : trip.gpsDistanceKm;
  final battery = trip.statsJson == null ? null : (jsonDecode(trip.statsJson!) as Map)['battery'];
  return {
    'schema': 'mileagelog.trip',
    'schema_version': lifeDataSchemaVersion,
    'id': trip.id,
    'name': trip.name,
    'title': title,
    'notes': trip.notes,
    'vehicle': vehicle == null
        ? {'id': trip.vehicleId, 'name': null, 'kind': null, 'ownership': null}
        : {'id': vehicle.id, 'name': vehicle.name, 'kind': vehicle.kind, 'ownership': vehicle.ownership},
    'started_by': trip.startedBy ?? 'manual',
    'start': _point(good.firstOrNull, trip.startAt, places, trip.startOdometerKm),
    'end': _point(good.lastOrNull, end, places, trip.endOdometerKm),
    'distance_km': _rn(km, 3),
    'duration_s': s != null && s.total.inSeconds > 0 ? s.total.inSeconds : end.difference(trip.startAt).inSeconds,
    'moving_s': s?.moving.inSeconds,
    'stopped_s': s?.stopped.inSeconds,
    'avg_kmh': _rn(s?.avgKmh, 1),
    'moving_avg_kmh': _rn(s?.movingAvgKmh, 1),
    'max_kmh': _rn(s?.maxKmh, 1),
    'stops': [
      for (final st in stops)
        {
          'arrive': isoLocal(st.arriveAt),
          'arrive_utc': isoUtc(st.arriveAt),
          'depart': st.departAt == null ? null : isoLocal(st.departAt!),
          'depart_utc': st.departAt == null ? null : isoUtc(st.departAt!),
          'duration_s': st.departAt?.difference(st.arriveAt).inSeconds,
          'lat': _rn(st.lat, 6),
          'lon': _rn(st.lon, 6),
          'name': st.name,
          'place': _place(st.lat == null ? null : placeAt((lat: st.lat!, lon: st.lon!), places)),
        },
    ],
    'driving': s == null
        ? null
        : {
            'short_stops': s.shortStops,
            'harsh_braking': s.harshBrakes,
            'harsh_acceleration': s.harshAccels,
            'climb_m': _r(s.elevationGainM, 0),
            'speed_band_km': {
              'urban': _r(s.bandKm[SpeedBand.urban] ?? 0, 3),
              'open_road': _r(s.bandKm[SpeedBand.openRoad] ?? 0, 3),
              'motorway': _r(s.bandKm[SpeedBand.motorway] ?? 0, 3),
            },
          },
    'roads': road == null
        ? null
        : {
            'road_km': {for (final c in RoadClass.values) c.name: _r(road.roadKm[c] ?? 0, 3)},
            'traffic_lights_passed': road.lightsPassed,
            'stopped_at_lights': road.stoppedAtLights,
            'red_phases': road.redPhases,
            'wait_at_lights_s': road.waitAtLights.inSeconds,
            'toll_roads': [for (final t in road.tolls) {'name': t.name, 'km': _r(t.km, 2)}],
          },
    'weather': w == null
        ? null
        : {
            'temp_c': _r(w.tempC, 1),
            'rain_mm': _r(w.rainMm, 1),
            'wmo_code': w.code,
            'label': weatherLabel(w.code, w.rainMm),
            'wind_kmh': _r(w.windKmh, 0),
            'wind_from_deg': _r(w.windFromDeg, 0),
          },
    'phone_battery': battery is Map ? {'start_pct': battery['start'], 'end_pct': battery['end'], 'charging': battery['charging']} : null,
    'expenses': [
      for (final e in [...expenses]..sort((a, b) => a.at.compareTo(b.at)))
        {'id': e.id, 'kind': e.kind, 'description': e.description, 'amount': _r(e.cost, 2), 'currency': 'NZD', 'time': isoLocal(e.at)},
    ],
    'track': includeTrack
        ? {
            'fields': ['t_utc', 'lat', 'lon', 'speed_mps', 'alt_m', 'accuracy_m'],
            'points': [
              for (final p in points)
                [
                  p.at.toUtc().millisecondsSinceEpoch ~/ 1000,
                  _r(p.lat, 6),
                  _r(p.lon, 6),
                  _rn(p.speedMps, 2),
                  _rn(p.altitudeM, 1),
                  _rn(p.accuracyM, 0),
                ],
            ],
          }
        : null,
  };
}

/// The document as written: content plus its revision and write time.
/// The revision only depends on the content, so an unchanged trip keeps it.
({String json, String revision}) finishDocument(Map<String, Object?> doc, DateTime now) {
  final revision = contentHash(jsonEncode(doc));
  final out = {...doc, 'revision': revision, 'written_at': isoUtc(now)};
  return (json: const JsonEncoder.withIndent(' ').convert(out), revision: revision);
}

/// What the app last wrote for a trip, kept on the phone so only changed
/// trips are sent and deletions can be noticed.
class SentTrip {
  final String path, revision, fingerprint;
  final DateTime start, end;
  final String vehicleId;
  const SentTrip({required this.path, required this.revision, required this.fingerprint, required this.start, required this.end, required this.vehicleId});

  Map<String, Object?> toJson() => {'p': path, 'r': revision, 'f': fingerprint, 's': isoUtc(start), 'e': isoUtc(end), 'v': vehicleId};
  static SentTrip fromJson(Map<String, Object?> j) => SentTrip(
        path: j['p'] as String,
        revision: j['r'] as String,
        fingerprint: j['f'] as String,
        start: DateTime.parse(j['s'] as String),
        end: DateTime.parse(j['e'] as String),
        vehicleId: j['v'] as String? ?? '',
      );
}

/// A trip that was sent and is now gone: deleted, or merged into another.
class Tombstone {
  final String id;
  final DateTime deletedAt;
  final String? mergedInto;
  const Tombstone(this.id, this.deletedAt, {this.mergedInto});

  Map<String, Object?> toJson() => {
        'schema': 'mileagelog.deleted_trip',
        'schema_version': lifeDataSchemaVersion,
        'id': id,
        'deleted_at': isoUtc(deletedAt),
        'reason': mergedInto == null ? 'deleted' : 'merged',
        'merged_into': mergedInto,
      };
  static Tombstone fromJson(Map<String, Object?> j) =>
      Tombstone(j['id'] as String, DateTime.parse(j['deleted_at'] as String), mergedInto: j['merged_into'] as String?);
}

/// The surviving trip a vanished one was merged into: a trip of the same
/// vehicle whose time span now covers it. Merging keeps the earliest trip.
String? mergedInto(SentTrip gone, Iterable<Trip> current) {
  for (final t in current) {
    if (t.vehicleId != gone.vehicleId || t.endAt == null) continue;
    if (!t.startAt.isAfter(gone.start.add(const Duration(seconds: 1))) && !t.endAt!.isBefore(gone.end.subtract(const Duration(seconds: 1)))) {
      return t.id;
    }
  }
  return null;
}

/// `manifest.json`: written last on every sync, so it lists exactly the
/// trips that exist. A trip missing from it has been deleted.
Map<String, Object?> manifestDocument({
  required DateTime now,
  required String appVersion,
  required String instanceId,
  required Map<String, SentTrip> trips,
  required List<Tombstone> deleted,
  required bool includeTrack,
}) {
  final list = trips.entries.toList()..sort((a, b) => a.value.start.compareTo(b.value.start));
  return {
    'schema': 'mileagelog.manifest',
    'schema_version': lifeDataSchemaVersion,
    'generator': {'app': 'MileageLog', 'version': appVersion, 'instance_id': instanceId},
    'written_at': isoUtc(now),
    'includes_track': includeTrack,
    'trip_count': list.length,
    'trips': [
      for (final e in list) {'id': e.key, 'path': e.value.path, 'revision': e.value.revision, 'start_utc': isoUtc(e.value.start), 'end_utc': isoUtc(e.value.end)},
    ],
    'deleted': [
      for (final d in [...deleted]..sort((a, b) => a.deletedAt.compareTo(b.deletedAt)))
        {'id': d.id, 'deleted_at': isoUtc(d.deletedAt), 'merged_into': d.mergedInto},
    ],
  };
}

/// `places.json`: the places named in the app (Home, Work…).
Map<String, Object?> placesDocument(List<Place> places, DateTime now) => {
      'schema': 'mileagelog.places',
      'schema_version': lifeDataSchemaVersion,
      'written_at': isoUtc(now),
      'radius_m': placeRadiusM,
      'places': [for (final p in places) {'id': p.id, 'name': p.name, 'lat': _r(p.lat, 6), 'lon': _r(p.lon, 6)}],
    };
