import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mileagelog/data/database.dart';
import 'package:mileagelog/data/repository.dart';
import 'package:mileagelog/domain/places.dart';
import 'package:mileagelog/settings.dart';
import 'package:mileagelog/sync/dropbox_client.dart';
import 'package:mileagelog/sync/lifedata_format.dart';
import 'package:mileagelog/sync/lifedata_sync.dart';
import 'package:mileagelog/trips/recorder.dart' show TripRecorder;
import 'package:shared_preferences/shared_preferences.dart';

import 'road_match_test.dart' show drive;
import 'trip_upgrades_test.dart' show saveTrip, shifted;

/// Files in memory instead of Dropbox.
class MemoryTarget implements SyncTarget {
  final files = <String, String>{};
  final log = <String>[];
  @override
  Future<void> write(String p, String c) async {
    files[p] = c;
    log.add('write $p');
  }

  @override
  Future<void> delete(String p) async {
    files.remove(p);
    log.add('delete $p');
  }

  Map<String, dynamic> json(String p) => jsonDecode(files[p]!) as Map<String, dynamic>;
}

void main() {
  test('times carry their UTC offset', () {
    final d = DateTime.utc(2026, 12, 12, 19, 12, 5);
    expect(isoUtc(d), '2026-12-12T19:12:05Z');
    final local = isoLocal(d);
    expect(DateTime.parse(local).toUtc(), d);
    expect(local, matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d$')));
  });

  test('Dropbox header escapes non-ASCII and paths join cleanly', () {
    expect(headerJson({'path': '/Café/a.json'}), r'{"path":"/Caf\u00e9/a.json"}');
    expect(dropboxPath('LifeData/MileageLog/', 'trips/2026/x.json'), '/LifeData/MileageLog/trips/2026/x.json');
    expect(dropboxPath('/', 'manifest.json'), '/manifest.json');
    final p = Pkce.generate();
    expect(p.challenge, isNot(contains('=')));
    expect(Pkce.challengeFor('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'), 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
    final u = dropboxAuthorizeUrl('abc', p.challenge);
    expect(u.queryParameters['token_access_type'], 'offline');
    expect(u.queryParameters.containsKey('redirect_uri'), isFalse);
  });

  test('Dropbox client refreshes an expired token and uploads with overwrite', () async {
    final calls = <String>[];
    final mock = MockClient((r) async {
      calls.add(r.url.path);
      if (r.url.path == '/oauth2/token') {
        expect(r.bodyFields['grant_type'], 'refresh_token');
        expect(r.bodyFields['client_id'], 'key');
        return http.Response(jsonEncode({'access_token': 'new', 'expires_in': 14400}), 200);
      }
      if (r.headers['Authorization'] == 'Bearer old') return http.Response('{"error":"expired_access_token"}', 401);
      expect(r.headers['Authorization'], 'Bearer new');
      if (r.url.path == '/2/files/upload') {
        expect(jsonDecode(r.headers['Dropbox-API-Arg']!)['mode'], 'overwrite');
        return http.Response('{}', 200);
      }
      return http.Response('{"error_summary":"path_lookup/not_found/"}', 409);
    });
    String? saved;
    final c = DropboxClient('key', client: mock)
      ..useTokens(access: 'old', expires: DateTime.now().add(const Duration(hours: 1)), refresh: 'r1')
      ..onTokens = (t) => saved = t.accessToken;
    await c.upload('/x/a.json', utf8.encode('{}'));
    await c.delete('/x/gone.json'); // not found is fine
    expect(saved, 'new');
    expect(calls, ['/2/files/upload', '/oauth2/token', '/2/files/upload', '/2/files/delete_v2']);
  });

  test('sync writes trips, sends only changes, and marks deletes and merges', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = await Settings.load();
    final db = AppDatabase(NativeDatabase.memory());
    final repo = Repository(db);
    final v = await repo.ensureVehicle();
    final a = shifted(drive(174.70, 174.71), DateTime(2026, 11, 8, 8));
    final b = shifted(drive(174.71, 174.72), a.last.at.add(const Duration(minutes: 10)));
    final c = shifted(drive(174.72, 174.73), DateTime(2026, 11, 9, 17));
    await saveTrip(repo, v.id, 'a', TripRecorder.defaultName(a.first.at), a);
    await saveTrip(repo, v.id, 'b', 'Second leg', b);
    await saveTrip(repo, v.id, 'c', 'Evening', c);
    await repo.upsertTrip(TripsCompanion.insert(id: 'rec', vehicleId: v.id, name: 'Recording', startAt: DateTime(2026, 11, 10), status: const Value('recording')));
    await repo.upsertExpense(ExpensesCompanion.insert(id: 'p1', vehicleId: v.id, at: b.first.at, kind: 'parking', description: 'Parking', cost: 4, tripId: const Value('b')));
    await settings.setPlaces([Place('home', 'Home', a.first.lat, a.first.lon)]);

    final target = MemoryTarget();
    final now = DateTime.utc(2026, 11, 10, 1);
    var r = await LifeDataSync.run(repo, settings, target, now: now, appVersion: '0.27.0+1');
    expect(r.sent, 3);
    expect(target.files.keys.toSet(), {'trips/2026/a.json', 'trips/2026/b.json', 'trips/2026/c.json', 'places.json', 'manifest.json'});
    expect(target.log.last, 'write manifest.json'); // manifest goes last

    final ta = target.json('trips/2026/a.json');
    expect(ta['schema'], 'mileagelog.trip');
    expect(ta['title'], 'From Home');
    expect(ta['start']['place'], {'id': 'home', 'name': 'Home'});
    expect(DateTime.parse(ta['start']['time'] as String).isAtSameMomentAs(a.first.at), isTrue);
    expect((ta['track']['points'] as List).length, a.length);
    expect(ta['distance_km'], greaterThan(0.5));
    expect(target.json('trips/2026/b.json')['expenses'].single['amount'], 4);
    final m = target.json('manifest.json');
    expect(m['trip_count'], 3);
    expect([for (final t in m['trips'] as List) t['id']], ['a', 'b', 'c']);

    // Nothing changed: nothing written.
    target.log.clear();
    r = await LifeDataSync.run(repo, settings, target, now: now);
    expect(r.sent, 0);
    expect(target.log, isEmpty);

    // Rename one: only that trip and the manifest.
    await repo.renameTrip('c', 'Gym');
    r = await LifeDataSync.run(repo, settings, target, now: now);
    expect(target.log, ['write trips/2026/c.json', 'write places.json', 'write manifest.json']);
    expect(target.json('trips/2026/c.json')['title'], 'Gym');

    // Merge a+b and delete c.
    target.log.clear();
    await repo.mergeTrips(['a', 'b']);
    await repo.deleteTrip('c');
    r = await LifeDataSync.run(repo, settings, target, now: now);
    expect(r.sent, 1);
    expect(r.deleted, 2);
    expect(target.files.containsKey('trips/2026/b.json'), isFalse);
    expect(target.json('deleted/b.json')['merged_into'], 'a');
    expect(target.json('deleted/b.json')['reason'], 'merged');
    expect(target.json('deleted/c.json')['reason'], 'deleted');
    final m2 = target.json('manifest.json');
    expect([for (final t in m2['trips'] as List) t['id']], ['a']);
    expect([for (final d in m2['deleted'] as List) d['id']]..sort(), ['b', 'c']);
    expect(target.json('trips/2026/a.json')['end']['time_utc'], isoUtc(b.last.at));

    // Route left out on request.
    await settings.setLifeDataTrack(false);
    await LifeDataSync.run(repo, settings, target, now: now);
    expect(target.json('trips/2026/a.json')['track'], isNull);
    expect(target.json('manifest.json')['includes_track'], isFalse);
  });
}
