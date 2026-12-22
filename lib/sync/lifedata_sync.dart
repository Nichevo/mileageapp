/// Keeps a Dropbox folder in step with the app's finished trips, for the
/// LifeData app to read. One JSON file per trip, a file per deleted or
/// merged trip, the named places, and a manifest written last.
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:package_info_plus/package_info_plus.dart';

import '../data/database.dart';
import '../data/repository.dart';
import '../domain/places.dart';
import '../settings.dart';
import '../trips/recorder.dart' show TripRecorder;
import 'dropbox_client.dart';
import 'lifedata_format.dart';

/// Where the files go. Dropbox in the app; a map in tests.
abstract class SyncTarget {
  Future<void> write(String relativePath, String content);
  Future<void> delete(String relativePath);
}

class DropboxTarget implements SyncTarget {
  final DropboxClient client;
  final String folder;
  DropboxTarget(this.client, this.folder);
  @override
  Future<void> write(String relativePath, String content) => client.upload(dropboxPath(folder, relativePath), utf8.encode(content));
  @override
  Future<void> delete(String relativePath) => client.delete(dropboxPath(folder, relativePath));
}

/// What has been written, so the next sync only sends changes.
class LifeDataState {
  final Map<String, SentTrip> trips;
  final Map<String, Tombstone> deleted;
  String? placesFingerprint;
  LifeDataState({Map<String, SentTrip>? trips, Map<String, Tombstone>? deleted, this.placesFingerprint})
      : trips = trips ?? {},
        deleted = deleted ?? {};

  String toJson() => jsonEncode({
        'trips': {for (final e in trips.entries) e.key: e.value.toJson()},
        'deleted': [for (final d in deleted.values) d.toJson()],
        'places': placesFingerprint,
      });

  static LifeDataState fromJson(String? s) {
    if (s == null || s.isEmpty) return LifeDataState();
    try {
      final j = jsonDecode(s) as Map<String, dynamic>;
      return LifeDataState(
        trips: {for (final e in ((j['trips'] as Map?) ?? const {}).entries) e.key as String: SentTrip.fromJson((e.value as Map).cast<String, Object?>())},
        deleted: {
          for (final d in ((j['deleted'] as List?) ?? const []))
            (d as Map)['id'] as String: Tombstone.fromJson(d.cast<String, Object?>()),
        },
        placesFingerprint: j['places'] as String?,
      );
    } catch (_) {
      return LifeDataState();
    }
  }
}

class LifeDataResult {
  int sent = 0, deleted = 0, unchanged = 0;
  /// Trips sent before that aren't on this phone, but too many at once to
  /// believe they were deleted.
  int held = 0;
  @override
  String toString() => [
        if (sent > 0) '$sent trip${sent == 1 ? '' : 's'} sent',
        if (deleted > 0) '$deleted removed',
        if (sent == 0 && deleted == 0) 'Up to date',
        if (held > 0) '$held trips sent before aren\'t on this phone, so they were left in Dropbox',
      ].join(', ');
}

/// The title the app shows: "Home → Work" while the trip has its automatic name.
String lifeDataTitle(Trip t, List<TripPoint> points, List<Place> places) {
  if (points.isEmpty || t.name != TripRecorder.defaultName(t.startAt)) return t.name;
  return placeTitle(placeAt((lat: points.first.lat, lon: points.first.lon), places), placeAt((lat: points.last.lat, lon: points.last.lon), places)) ?? t.name;
}

class LifeDataSync {
  /// Sends every changed trip to [target]. Saves progress as it goes, so an
  /// interrupted sync picks up where it stopped.
  static Future<LifeDataResult> run(
    Repository repo,
    Settings settings,
    SyncTarget target, {
    DateTime? now,
    String appVersion = '',
  }) async {
    final at = now ?? DateTime.now();
    final state = LifeDataState.fromJson(settings.lifeDataState);
    final fresh = state.trips.isEmpty && state.deleted.isEmpty;
    final result = LifeDataResult();
    final track = settings.lifeDataTrack;
    final places = settings.places;
    final placesJson = Place.listToJson(places);
    final db = repo.db;

    final trips = [for (final t in await db.select(db.trips).get()) if (syncableTrip(t)) t];
    final vehicles = {for (final v in await repo.vehicles()) v.id: v};
    final tripExpenses = <String, List<Expense>>{};
    for (final e in await (db.select(db.expenses)..where((e) => e.tripId.isNotNull())).get()) {
      (tripExpenses[e.tripId!] ??= []).add(e);
    }

    Future<void> save() => settings.setLifeDataState(state.toJson());

    var sinceSave = 0;
    for (final t in trips) {
      final v = vehicles[t.vehicleId];
      final ex = tripExpenses[t.id] ?? const <Expense>[];
      final fingerprint = contentHash(jsonEncode([
        lifeDataWriterVersion, track, placesJson, t.name, t.notes, t.vehicleId, v?.name, v?.kind, v?.ownership,
        t.startAt.toUtc().toIso8601String(), t.endAt?.toUtc().toIso8601String(), t.statsJson, t.startOdometerKm, t.endOdometerKm, t.startedBy, t.gpsDistanceKm,
        [for (final e in ex) [e.id, e.kind, e.description, e.cost, e.at.toUtc().toIso8601String()]],
      ]));
      final sent = state.trips[t.id];
      if (sent != null && sent.fingerprint == fingerprint) {
        result.unchanged++;
        continue;
      }
      final points = await repo.tripPoints(t.id);
      final stops = await repo.tripStops(t.id);
      final doc = tripDocument(
        trip: t,
        vehicle: v,
        title: lifeDataTitle(t, points, places),
        points: points,
        stops: stops,
        places: places,
        expenses: ex,
        includeTrack: track,
      );
      final out = finishDocument(doc, at);
      final path = tripPath(t);
      await target.write(path, out.json);
      if (sent != null && sent.path != path) await target.delete(sent.path);
      // Back again after a restore: no longer deleted.
      if (state.deleted.remove(t.id) != null) await target.delete(tombstonePath(t.id));
      state.trips[t.id] = SentTrip(path: path, revision: out.revision, fingerprint: fingerprint, start: t.startAt, end: t.endAt!, vehicleId: t.vehicleId);
      result.sent++;
      if (++sinceSave >= 10) {
        sinceSave = 0;
        await save();
      }
    }

    // Trips sent before that are gone: deleted, or merged into another.
    final ids = {for (final t in trips) t.id};
    final missing = [...state.trips.keys.where((id) => !ids.contains(id))];
    // Most of them gone at once means a new or reset phone whose trips haven't
    // been restored yet, not a clear-out: LifeData keeps its copies.
    if (missing.length > 5 && missing.length * 2 > state.trips.length) {
      result.held = missing.length;
      missing.clear();
    }
    for (final id in missing) {
      final gone = state.trips[id]!;
      final stone = Tombstone(id, at, mergedInto: mergedInto(gone, trips));
      await target.write(tombstonePath(id), const JsonEncoder.withIndent(' ').convert(stone.toJson()));
      await target.delete(gone.path);
      state.trips.remove(id);
      state.deleted[id] = stone;
      result.deleted++;
      await save();
    }

    final pf = contentHash(placesJson);
    if (state.placesFingerprint != pf || result.sent > 0 || result.deleted > 0) {
      await target.write('places.json', const JsonEncoder.withIndent(' ').convert(placesDocument(places, at)));
      state.placesFingerprint = pf;
    }

    if (result.sent > 0 || result.deleted > 0 || fresh) {
      final manifest = manifestDocument(
        now: at,
        appVersion: appVersion,
        instanceId: settings.lifeDataInstance,
        trips: state.trips,
        deleted: state.deleted.values.toList(),
        includeTrack: track,
      );
      await target.write('manifest.json', const JsonEncoder.withIndent(' ').convert(manifest));
    }
    await save();
    await settings.setLifeDataResult(at: at);
    return result;
  }

  static bool get connected => _connected;
  static bool _connected = false;

  /// A Dropbox client with the saved tokens, or null when not set up.
  static DropboxClient? client(Settings settings) {
    final key = settings.dropboxAppKey, refresh = settings.dropboxRefreshToken;
    _connected = key != null && refresh != null;
    if (!_connected) return null;
    return DropboxClient(key!)
      ..useTokens(access: settings.dropboxAccessToken, expires: settings.dropboxAccessExpires, refresh: refresh!)
      ..onTokens = (t) => settings.setDropboxTokens(access: t.accessToken, expires: t.expiresAt, refresh: t.refreshToken);
  }

  static Future<LifeDataResult>? _running;
  static Timer? _timer;

  /// Syncs now (or joins a sync already running). Records any error.
  static Future<LifeDataResult> syncNow(Repository repo, Settings settings) {
    final running = _running;
    if (running != null) return running;
    final f = () async {
      final c = client(settings);
      if (c == null) throw StateError('Connect Dropbox first.');
      try {
        final info = await PackageInfo.fromPlatform();
        return await run(repo, settings, DropboxTarget(c, settings.lifeDataFolder), appVersion: '${info.version}+${info.buildNumber}');
      } catch (e) {
        await settings.setLifeDataResult(error: e.toString());
        rethrow;
      }
    }();
    _running = f;
    f.whenComplete(() => _running = null).ignore();
    return f;
  }

  /// Syncs a little later when turned on, so a burst of changes (a trip
  /// saved, then its road and weather lookups) goes in one go.
  static void schedule(Repository repo, Settings settings, {Duration delay = const Duration(seconds: 20)}) {
    if (!settings.lifeDataEnabled || settings.dropboxRefreshToken == null) return;
    _timer?.cancel();
    _timer = Timer(delay, () => syncNow(repo, settings).then((_) {}, onError: (_) {}));
  }

  /// Schedules a sync whenever trips or their tolls and parking change.
  static StreamSubscription<void> watch(Repository repo, Settings settings) {
    final db = repo.db;
    return db
        .tableUpdates(TableUpdateQuery.onAllTables([db.trips, db.expenses, db.tripStops]))
        .listen((_) => schedule(repo, settings, delay: const Duration(seconds: 45)));
  }

  /// Forgets what was sent, so the next sync writes every trip again.
  static Future<void> resendAll(Settings settings) => settings.setLifeDataState(null);
}
