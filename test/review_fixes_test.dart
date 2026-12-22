import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/sheets/v4.dart' as sheets;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mileagelog/app.dart';
import 'package:mileagelog/backup/backup.dart';
import 'package:mileagelog/data/database.dart';
import 'package:mileagelog/data/repository.dart';
import 'package:mileagelog/domain/ownership_cost.dart';
import 'package:mileagelog/domain/places.dart';
import 'package:mileagelog/domain/reminders.dart';
import 'package:mileagelog/domain/route_compare.dart';
import 'package:mileagelog/domain/stats.dart';
import 'package:mileagelog/domain/trip_stats.dart';
import 'package:mileagelog/import/sheet_csv.dart';
import 'package:mileagelog/settings.dart';
import 'package:mileagelog/sync/lifedata_sync.dart';
import 'package:mileagelog/sync/sheets_sync.dart';
import 'package:mileagelog/trips/recorder.dart';
import 'package:mileagelog/ui/fillup_form.dart';
import 'package:mileagelog/ui/import_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lifedata_test.dart' show MemoryTarget;
import 'road_match_test.dart' show drive;
import 'trip_upgrades_test.dart' show saveTrip, shifted;

/// Just enough of the Sheets API: tabs of rows that can be read, appended,
/// updated and cleared.
class FakeSheets {
  final tabs = <String, List<List<Object?>>>{'Sheet1': [SheetsSync.legacyHeader]};
  bool failSheet1 = false;

  late final api = sheets.SheetsApi(MockClient(_handle));

  http.Response _json(Object o) => http.Response(jsonEncode(o), 200, headers: {'content-type': 'application/json'});

  Future<http.Response> _handle(http.Request r) async {
    final path = Uri.decodeComponent(r.url.path);
    if (path.endsWith(':batchUpdate')) {
      tabs['FillUps'] = [];
      return _json({});
    }
    final m = RegExp(r'/values/(\w+)!([A-Z]+)(\d+)(?::[A-Z]+\d*)?(:append|:clear)?$').firstMatch(path);
    if (m == null) {
      return _json({
        'sheets': [
          for (final t in tabs.keys)
            {
              'properties': {'title': t},
            },
        ],
      });
    }
    final tab = tabs[m[1]!]!;
    final row = int.parse(m[3]!);
    if (m[4] == ':append') {
      if (m[1] == 'Sheet1' && failSheet1) return http.Response('{"error":{"code":500,"message":"no"}}', 500, headers: {'content-type': 'application/json'});
      tab.add(((jsonDecode(r.body) as Map)['values'] as List).first as List<Object?>);
      return _json({
        'updates': {'updatedRange': '${m[1]}!A${tab.length}:P${tab.length}'},
      });
    }
    if (m[4] == ':clear') {
      tab[row - 1] = [];
      return _json({});
    }
    if (r.method == 'PUT') {
      while (tab.length < row) {
        tab.add([]);
      }
      if (m[2] == 'A') tab[row - 1] = ((jsonDecode(r.body) as Map)['values'] as List).first as List<Object?>;
      return _json({});
    }
    if (m[2] == 'P') {
      return _json({
        'values': [
          ['Vehicle'],
        ],
      });
    }
    return _json({
      'values': [for (final x in tab.skip(row - 1)) x.isEmpty ? <Object?>[] : [x.first]],
    });
  }
}

EnergyEventsCompanion fill(String id, String vehicle, DateTime at, double odo, {double litres = 40, double cost = 100, String source = 'app', String? ref, String? payment, double? share, bool full = true}) =>
    EnergyEventsCompanion.insert(
      id: id,
      vehicleId: vehicle,
      at: at,
      odometerKm: odo,
      quantity: litres,
      cost: cost,
      isFull: Value(full),
      source: Value(source),
      sourceRef: Value(ref),
      paymentNote: Value(payment),
      sharetankLitres: Value(share),
    );

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  late AppDatabase db;
  late Repository repo;
  late Settings settings;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    repo = Repository(db);
    settings = await Settings.load();
  });
  tearDown(() => db.close());

  test('opens on a vehicle that exists and is in use', () async {
    final a = await repo.addVehicle('Old car', 'petrol');
    final b = await repo.addVehicle('New car', 'petrol');
    expect((await repo.startVehicle('gone')).id, a.id);
    expect((await repo.startVehicle(b.id)).id, b.id);
    await repo.setArchived(a.id, true);
    expect((await repo.startVehicle(a.id)).id, b.id);
  });

  group('recordings', () {
    late Directory dir;
    late Vehicle v;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('trips');
      v = await repo.ensureVehicle();
    });
    tearDown(() => dir.delete(recursive: true));

    final t0 = DateTime(2026, 12, 1, 8);
    String csv([int n = 60]) => [
          for (var i = 0; i < n; i++) '${t0.add(Duration(seconds: i * 5)).millisecondsSinceEpoch},${-41 + i * 0.0008},174.0,17.8,5,10',
        ].join('\n');
    Future<void> put(String id, {String? meta, String? points, bool ended = true}) async {
      await File('${dir.path}/$id.meta.json').writeAsString(meta ??
          jsonEncode({'id': id, 'startAt': t0.millisecondsSinceEpoch, 'startedBy': 'manual', if (ended) 'endAt': t0.add(const Duration(minutes: 5)).millisecondsSinceEpoch}));
      await File('${dir.path}/$id.csv').writeAsString(points ?? csv());
    }

    test('a trip that starts while others are being saved is not cut short', () async {
      await put('done');
      await put('live', ended: false);
      // Nothing was recording when the save began; "live" started since.
      expect(await TripRecorder.ingestFrom(dir, repo, v.id, current: () async => 'live'), 1);
      expect((await repo.trip('done'))!.status, 'done');
      expect((await repo.trip('live'))!.status, 'recording');
      expect(await File('${dir.path}/live.csv').exists(), isTrue);
      expect(await File('${dir.path}/done.csv').exists(), isFalse);
    });

    test('a damaged summary file does not lose the trip or block the rest', () async {
      await put('a-broken', meta: '{"id":"a-bro');
      await put('b-odd', meta: '{"id":"b-odd","startAt":"soon"}');
      await put('c-fine');
      expect(await TripRecorder.ingestFrom(dir, repo, v.id, current: () async => null), 2);
      final saved = (await repo.trip('a-broken'))!;
      expect(saved.startAt, t0);
      expect(saved.gpsDistanceKm, greaterThan(4));
      expect(await repo.trip('b-odd'), isNull);
      expect(await File('${dir.path}/b-odd.csv').exists(), isTrue); // kept, not thrown away
    });

    test('a recording that left nothing behind is cleared away', () async {
      await repo.upsertTrip(TripsCompanion.insert(id: 'ghost', vehicleId: v.id, name: 'x', startAt: t0, status: const Value('recording')));
      await repo.upsertTrip(TripsCompanion.insert(id: 'live', vehicleId: v.id, name: 'x', startAt: t0, status: const Value('recording')));
      await TripRecorder.ingestFrom(dir, repo, v.id, current: () async => 'live');
      expect(await repo.trip('ghost'), isNotNull);
      await TripRecorder.ingestFrom(dir, repo, v.id, tidy: true, current: () async => 'live');
      expect(await repo.trip('ghost'), isNull);
      expect(await repo.trip('live'), isNotNull);
    });

    test('the live view reads only new points, and waits for whole lines', () async {
      final f = File('${dir.path}/x.csv');
      final lines = csv(4).split('\n');
      await f.writeAsString('${lines[0]}\n${lines[1]}\n${lines[2].substring(0, 20)}');
      final live = LiveTrip();
      expect(await live.follow('x', f), isTrue);
      expect(live.samples.length, 2);
      expect(await live.follow('x', f), isFalse);
      await f.writeAsString('${lines[2].substring(20)}\n${lines[3]}\n', mode: FileMode.append);
      expect(await live.follow('x', f), isTrue);
      expect(live.samples.map((s) => s.lat), [-41, closeTo(-40.9992, 1e-9), closeTo(-40.9984, 1e-9), closeTo(-40.9976, 1e-9)]);
      expect(await live.follow(null, null), isTrue);
      expect(live.samples, isEmpty);
    });
  });

  test('a stop hidden in a silence between points is counted', () {
    final t0 = DateTime(2026, 12, 1, 8);
    var at = t0;
    var lat = -41.0;
    final s = <GpsSample>[GpsSample(at, lat, 174, speedMps: 14)];
    void go(int sec, double metres, double mps) {
      at = at.add(Duration(seconds: sec));
      lat += metres / 111195;
      s.add(GpsSample(at, lat, 174, speedMps: mps));
    }

    for (var i = 0; i < 20; i++) {
      go(5, 70, 14);
    }
    go(45, 40, 6); // slowed, sat 35 s or so at a light, pulled away
    for (var i = 0; i < 20; i++) {
      go(5, 70, 14);
    }
    go(20, 280, 14); // just a slow phone: the distance fits the speed
    final st = computeTripStats(s);
    expect(st.shortStops, 1);
    expect(st.stopped.inSeconds, inInclusiveRange(28, 42));
    expect(st.distanceKm, closeTo(3.12, 0.02));
    expect(st.total, st.stopped + st.moving);
  });

  test('round trips compare only with ones that went to the same place', () {
    List<GpsSample> outAndBack(double km, {double lon = 174}) {
      final n = (km * 20).round();
      return [
        for (var i = 0; i <= n * 2; i++)
          GpsSample(DateTime(2026, 12, 1, 8).add(Duration(seconds: i * 4)), -41 + (i <= n ? i : 2 * n - i) * 0.05 / 111.195, lon, speedMps: 12.5),
      ];
    }

    final shop = Track.from('shop', outAndBack(3)), shop2 = Track.from('shop2', outAndBack(3.1)), beach = Track.from('beach', outAndBack(20));
    expect(sameJourney(shop, [shop, shop2, beach])!.runs.map((r) => r.track.id).toSet(), {'shop', 'shop2'});
    expect(sameJourney(beach, [shop, shop2, beach]), isNull);
  });

  group('sums', () {
    test('days are counted on the calendar, whatever the clocks do', () {
      // NZ clocks go forward on the last Sunday of September.
      expect(daysBetween(DateTime(2026, 9, 26), DateTime(2026, 9, 28)), 2);
      expect(daysBetween(DateTime(2026, 9, 26, 23, 59), DateTime(2026, 9, 27, 0, 1)), 1);
      expect(daysBetween(DateTime(2026, 9, 28), DateTime(2026, 9, 26)), -2);
    });

    test('the level after a partial fill is what was left plus what went in', () {
      final d = DateTime(2026, 1, 1);
      FuelRow r(double odo, double l, bool full) => FuelRow(at: d, odometerKm: odo, quantity: l, cost: 1, isFull: full);
      double? level(List<FuelRow> rows) => levelAfterLastFill(rows, tankSize: 50, recentPer100: 10);
      expect(level([r(1000, 40, true)]), 50);
      expect(level([r(1000, 40, true), r(1400, 10, false)]), closeTo(20, 1e-9));
      expect(level([r(1000, 40, true), r(1400, 10, false), r(1500, 45, false)]), 50); // can't overfill
      expect(level([r(1000, 40, false)]), 50); // nothing better to go on
    });

    test('a reminder with an estimated date keeps its key as the estimate moves', () {
      List<String> keys(DateTime due) => [
            for (final p in planReminders([ReminderSource(id: 'oil', title: 'Oil', body: '', dueOn: due, cycle: '150000km')], now: DateTime(2026, 12, 1))) p.key,
          ];
      expect(keys(DateTime(2027, 1, 10)), isNotEmpty);
      expect(keys(DateTime(2027, 1, 10)), keys(DateTime(2027, 1, 12)));
    });

    test('the cost trend leaves out the month in progress', () {
      final items = [for (var m = 0; m < 30; m++) CostItem(DateTime(2024, 7 + m, 20), CostCategory.fuel, 100)];
      final now = DateTime(2026, 12, 22);
      final tr = costTrend(costPeriods(items, ValueCurve([]), const [], Period.month, now: DateTime(2026, 12, 5)), DateTime(2026, 12, 5));
      expect((tr.recentTotal, tr.beforeTotal), (1200, 1200));
      expect(costTrend(costPeriods(items, ValueCurve([]), const [], Period.month, now: now), now).change, 0);
    });
  });

  test('trip ends go by time, and deleting a trip lets go of its tolls', () async {
    final v = await repo.ensureVehicle();
    final t0 = DateTime(2026, 12, 1, 8);
    TripPointsCompanion p(int min, double lat) => TripPointsCompanion.insert(tripId: 't', at: t0.add(Duration(minutes: min)), lat: lat, lon: 174);
    // Stored out of order, as after merging an earlier trip in.
    await repo.saveRecordedTrip(TripsCompanion.insert(id: 't', vehicleId: v.id, name: 'x', startAt: t0, status: const Value('done')), [p(10, -40), p(20, -39), p(0, -42), p(5, -41)], []);
    final e = (await repo.allTripEnds(v.id))['t']!;
    expect((e.from.lat, e.to.lat), (-42, -39));
    await repo.upsertExpense(ExpensesCompanion.insert(id: 'toll', vehicleId: v.id, at: t0, kind: 'toll', description: 'Toll', cost: 2.6, tripId: const Value('t')));
    await repo.deleteTrip('t');
    expect((await repo.expense('toll'))!.tripId, isNull);
  });

  test('importing the sheet again after rows moved adds only what is new', () async {
    final v = await repo.ensureVehicle();
    const head = 'Trip (km),Litres,Cost,Odemeter,Date,Location,Comments';
    const a = '400,30,75,1000,01/03/2026,Z,', b = '410,31,76,1410,15/03/2026,BP,', c = '420,32,77,1830,30/03/2026,Z,';
    await repo.importSheet(parseSheetCsv([head, a, b].join('\n')), vehicleId: v.id);
    await repo.upsertEvent(fill('mine', v.id, DateTime(2026, 4, 10, 17, 30), 2250, litres: 33, payment: 'Pump price'), enqueue: false);
    // A row added at the top, and the app's own fill-up now on the sheet too.
    const app = '420,33,100,2250,10/04/2026,,';
    final s = await repo.importSheet(parseSheetCsv([head, c, a, b, app].join('\n')), vehicleId: v.id);
    expect((s.fuelAdded, s.fuelUpdated, s.fuelKept), (1, 2, 1));
    final all = await repo.events(v.id);
    expect(all.map((e) => e.odometerKm), [1000, 1410, 1830, 2250]);
    expect(all.last.at.hour, 17); // untouched
    // A row corrected in the sheet still updates in place.
    final s2 = await repo.importSheet(parseSheetCsv([head, c, a, b.replaceFirst('1410', '1415'), app].join('\n')), vehicleId: v.id);
    expect((s2.fuelAdded, s2.fuelUpdated, s2.fuelKept), (0, 3, 1));
    expect((await repo.events(v.id)).map((e) => e.odometerKm), [1000, 1415, 1830, 2250]);
  });

  test('CSV files keep macrons and lose the byte order mark', () {
    expect(decodeCsvBytes([0xEF, 0xBB, 0xBF, ...utf8.encode('Taupō')]), 'Taupō');
  });

  group('Google Sheets', () {
    late FakeSheets server;
    late Vehicle v;
    setUp(() async {
      server = FakeSheets();
      v = await repo.ensureVehicle();
    });
    Future<int> flush() => SheetsSync(repo, 'id', api: server.api).flush();

    test('a fill-up added then edited in one go updates its own row', () async {
      await repo.upsertEvent(fill('a', v.id, DateTime(2026, 12, 1), 1000));
      await repo.upsertEvent(fill('b', v.id, DateTime(2026, 12, 8), 1400));
      expect(await flush(), 2);
      await repo.upsertEvent(fill('b', v.id, DateTime(2026, 12, 8), 1400, cost: 90));
      await repo.upsertEvent(fill('b', v.id, DateTime(2026, 12, 8), 1400, cost: 95));
      await repo.deleteEvent('a');
      await repo.upsertEvent(fill('c', v.id, DateTime(2026, 12, 15), 1800));
      expect(await flush(), 3);
      expect(await repo.pendingSync(), isEmpty);
      final rows = server.tabs['FillUps']!;
      expect(rows.length, 4);
      expect(rows[1], isEmpty);
      expect((rows[2][0], rows[2][5], rows[3][0]), ('b', 95, 'c'));
      expect(server.tabs['Sheet1']!.length, 4); // heading and three fill-ups, once each
    });

    test('when only Sheet1 fails, only Sheet1 is tried again', () async {
      await repo.upsertEvent(fill('a', v.id, DateTime(2026, 12, 1), 1000));
      server.failSheet1 = true;
      await expectLater(flush(), throwsA(anything));
      server.failSheet1 = false;
      await flush();
      expect(server.tabs['FillUps']!.length, 2);
      expect(server.tabs['Sheet1']!.length, 2);
      expect(await repo.pendingSync(), isEmpty);
    });

    test("a second car's rows say whose they are", () async {
      await (db.update(db.vehicles)..where((x) => x.id.equals(v.id))).write(VehiclesCompanion(createdAt: Value(DateTime(2020))));
      final b = await repo.addVehicle('Ute', 'diesel');
      await repo.upsertEvent(fill('a', v.id, DateTime(2026, 12, 1), 1000));
      await repo.upsertEvent(fill('b', b.id, DateTime(2026, 12, 1), 5000));
      await flush();
      expect(server.tabs['FillUps']![2].last, 'Ute');
      expect(server.tabs['Sheet1']![1].last, '');
      expect(server.tabs['Sheet1']![2].last, '(Ute)');
    });
  });

  test('LifeData keeps its trips when the phone has lost them', () async {
    final v = await repo.ensureVehicle();
    final target = MemoryTarget();
    final t0 = DateTime(2026, 12, 1, 8);
    for (var i = 0; i < 8; i++) {
      await saveTrip(repo, v.id, 't$i', 'Trip $i', shifted(drive(174.70, 174.71), t0.add(Duration(days: i))));
    }
    await LifeDataSync.run(repo, settings, target);
    for (var i = 0; i < 7; i++) {
      await repo.deleteTrip('t$i');
    }
    final r = await LifeDataSync.run(repo, settings, target);
    expect((r.deleted, r.held), (0, 7));
    expect(target.files.keys.where((k) => k.startsWith('trips/')).length, 8);
  });

  test('restoring on a new phone brings the vehicle and settings, not sign-ins', () async {
    final v = await repo.addVehicle('Family car', 'petrol');
    await repo.upsertEvent(fill('a', v.id, DateTime(2026, 12, 1), 1000), enqueue: false);
    await settings.setActiveVehicleId(v.id);
    await settings.setPlaces([const Place('p', 'Home', -41, 174)]);
    await settings.setHomeRateCents(30);
    await settings.setRucUntilKm(v.id, 160000);
    await settings.setReminderTime(7, 30);
    await settings.dismissPlace('x');
    await settings.setVehicleCar(v.id, (address: '00:11', name: 'Car'));
    await settings.setCarjamKey('secret-key');
    await settings.setDropboxTokens(refresh: 'secret-token');
    final json = await exportBackupJson(db, settings: settings);
    expect(json, isNot(contains('secret')));

    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({'reminderHour': 10});
    final db2 = AppDatabase(NativeDatabase.memory());
    final repo2 = Repository(db2);
    final s2 = await Settings.load();
    final blank = await repo2.ensureVehicle();
    await s2.setActiveVehicleId(blank.id);
    await restoreBackupJson(db2, json, settings: s2);
    expect(s2.activeVehicleId, v.id);
    expect((await repo2.vehicles()).map((x) => x.name), ['Family car']);
    expect(s2.places.single.name, 'Home');
    expect((s2.homeRateCents, s2.rucUntilKm(v.id)), (30, 160000));
    expect((s2.reminderHour, s2.reminderMinute), (10, 30)); // what's set here wins
    expect(s2.dismissedPlaces, ['x']);
    expect(s2.vehicleForCar('00:11'), v.id);
    await db2.close();
  });

  test('old backup files are cleared out', () async {
    final dir = await Directory.systemTemp.createTemp('backups');
    for (final d in ['2026-10-01', '2026-11-01', '2026-12-01']) {
      await File('${dir.path}/mileagelog-backup-${d}T08-00-00.json').writeAsString('{}');
    }
    await File('${dir.path}/other.json').writeAsString('{}');
    await pruneBackups(dir);
    final left = [await for (final f in dir.list()) f.path.split('/').last]..sort();
    expect(left, ['mileagelog-backup-2026-11-01T08-00-00.json', 'mileagelog-backup-2026-12-01T08-00-00.json', 'other.json']);
    await dir.delete(recursive: true);
  });

  test('changing an earlier Sharetank fill-up re-costs the later ones', () async {
    final v = await repo.ensureVehicle();
    final d = DateTime(2026, 12, 1);
    await repo.upsertFuelCredit(FuelCreditsCompanion.insert(id: 'c1', at: d, litres: 50, cost: 100)); // $2.00
    await repo.upsertFuelCredit(FuelCreditsCompanion.insert(id: 'c2', at: d.add(const Duration(days: 1)), litres: 50, cost: 150)); // $3.00
    await repo.upsertEvent(fill('a', v.id, d.add(const Duration(days: 5)), 1000, litres: 50, cost: 99, share: 50), enqueue: false);
    await repo.upsertEvent(fill('b', v.id, d.add(const Duration(days: 9)), 1400, litres: 40, cost: 120, share: 40), enqueue: false);
    // "a" was corrected to 10 L, with a cost typed by hand.
    await repo.upsertEvent(fill('a', v.id, d.add(const Duration(days: 5)), 1000, litres: 10, cost: 21, share: 10), enqueue: false);
    await repo.recostSharetank(after: d.add(const Duration(days: 5)), except: 'a');
    expect((await repo.events(v.id)).map((e) => e.cost), [21, 80]);
  });

  group('fill-up form', () {
    Future<void> open(WidgetTester tester, {EnergyEvent? existing}) async {
      tester.view.physicalSize = const Size(900, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await settings.setUseGps(false);
      await tester.pumpWidget(AppScope(repo: repo, settings: settings, child: MaterialApp(home: FillUpForm(existing: existing))));
      await settle(tester);
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    }

    testWidgets('an edited fill-up stays with its own vehicle', (tester) async {
      final a = (await tester.runAsync(() => repo.addVehicle('A', 'petrol')))!;
      final b = (await tester.runAsync(() => repo.addVehicle('B', 'petrol')))!;
      await tester.runAsync(() => repo.upsertEvent(fill('x', a.id, DateTime(2026, 12, 1), 1000), enqueue: false));
      await settings.setActiveVehicleId(b.id);
      await open(tester, existing: (await tester.runAsync(() => repo.events(a.id)))!.single);
      await tester.enterText(find.widgetWithText(TextFormField, 'Total \$'), '88');
      await tester.tap(find.text('Save changes'));
      await settle(tester);
      final after = (await tester.runAsync(() => repo.events(a.id)))!;
      expect(after.single.cost, 88);
      await close(tester);
    });

    testWidgets('a long gap or lower reading asks, and can be saved', (tester) async {
      final v = (await tester.runAsync(() => repo.ensureVehicle()))!;
      await tester.runAsync(() => repo.upsertEvent(fill('x', v.id, DateTime(2026, 12, 1), 10000), enqueue: false));
      await settings.setActiveVehicleId(v.id);
      await settings.setLastStation('Z Taupō');
      await open(tester);
      expect(find.widgetWithText(TextField, 'Z Taupō'), findsOneWidget); // it used to save this without showing it
      await tester.enterText(find.widgetWithText(TextFormField, 'Odometer (km)'), '12000');
      await tester.enterText(find.widgetWithText(TextFormField, 'Litres'), '40');
      await tester.enterText(find.widgetWithText(TextFormField, 'Total \$'), '100');
      await tester.pump();
      await tester.tap(find.text('Save fill-up'));
      await settle(tester);
      expect(find.text('Is 12,000 km right?'), findsOneWidget);
      await tester.tap(find.text('Change it'));
      await settle(tester);
      await tester.enterText(find.widgetWithText(TextFormField, 'Odometer (km)'), '9000');
      await tester.tap(find.text('Save fill-up'));
      await settle(tester);
      expect(find.textContaining('lower than the 10,000 km'), findsOneWidget);
      await tester.tap(find.text('Save anyway'));
      await settle(tester);
      expect((await tester.runAsync(() => repo.events(v.id)))!.map((e) => e.odometerKm), [9000, 10000]);
      await close(tester);
    });
  });
}
