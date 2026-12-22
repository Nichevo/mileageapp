/// One-way export of fill-ups to the user's Google Sheet.
///
/// `Sheet1` keeps the original seven-column layout so the existing sheet keeps
/// working; a `FillUps` tab gets the full detail with the row UUID in column A
/// so edits made in the app update the right row.
///
/// Needs a Google OAuth client ID for Android, configured outside the repo
/// (see .env.example). Without one, sign-in fails and the queue just waits.
library;

import 'dart:async';

import 'package:drift/drift.dart' hide Column;
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/sheets/v4.dart' as sheets;
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../data/repository.dart';
import '../settings.dart';

class SheetsSync {
  final Repository repo;
  final String spreadsheetId;
  final sheets.SheetsApi? _given;
  /// [api] is for tests; otherwise the signed-in Google account is used.
  SheetsSync(this.repo, this.spreadsheetId, {sheets.SheetsApi? api}) : _given = api;

  static final GoogleSignIn _signIn = GoogleSignIn(scopes: const [sheets.SheetsApi.spreadsheetsScope]);

  static const legacyHeader = ['Trip (km)', 'Litres', 'Cost', 'Odemeter', 'Date', 'Location', 'Comments'];
  static const fillUpsHeader = [
    'ID', 'Date', 'Odometer km', 'Trip km', 'Litres', 'Cost', 'Price/L', 'Full tank',
    'Station', 'Fuel', 'Payment', 'Notes', 'Lat', 'Lon', 'Source', 'Vehicle'
  ];

  static Future<GoogleSignInAccount?> signIn() async =>
      await _signIn.signInSilently() ?? await _signIn.signIn();

  static Future<void> signOut() => _signIn.signOut();

  static Future<GoogleSignInAccount?> currentUser() => _signIn.signInSilently();

  Future<sheets.SheetsApi> _api({required bool ask}) async {
    final account = ask ? await signIn() : await currentUser();
    if (account == null) throw StateError('Google sign-in cancelled');
    final client = await _signIn.authenticatedClient();
    if (client == null) throw StateError('No authenticated Google client');
    return sheets.SheetsApi(client);
  }

  static String _d(DateTime d) => DateFormat('dd/MM/yyyy').format(d);

  List<Object> legacyRow(EnergyEvent e, {double? tripKm, String? vehicle}) => [
        (e.tripKm ?? tripKm ?? '').toString(),
        e.quantity,
        e.cost,
        e.odometerKm,
        _d(e.at),
        e.stationName ?? '',
        [if (e.paymentNote != null) e.paymentNote!.toLowerCase(), if (e.notes != null) e.notes!, if (vehicle != null) '($vehicle)'].join(' '),
      ];

  List<Object> fullRow(EnergyEvent e, {double? tripKm, String? vehicle}) => [
        e.id,
        e.at.toIso8601String(),
        e.odometerKm,
        e.tripKm ?? tripKm ?? '',
        e.quantity,
        e.cost,
        e.quantity > 0 ? (e.cost / e.quantity) : '',
        e.isFull ? 'yes' : 'no',
        e.stationName ?? '',
        e.fuelType ?? '',
        e.paymentNote ?? '',
        e.notes ?? '',
        e.lat ?? '',
        e.lon ?? '',
        e.source,
        vehicle ?? '',
      ];

  /// Makes sure the `FillUps` tab exists with its header.
  Future<void> ensureTabs(sheets.SheetsApi api) async {
    final ss = await api.spreadsheets.get(spreadsheetId);
    final titles = ss.sheets?.map((s) => s.properties?.title).whereType<String>().toSet() ?? {};
    if (!titles.contains('FillUps')) {
      await api.spreadsheets.batchUpdate(
        sheets.BatchUpdateSpreadsheetRequest(requests: [
          sheets.Request(addSheet: sheets.AddSheetRequest(properties: sheets.SheetProperties(title: 'FillUps'))),
        ]),
        spreadsheetId,
      );
      await api.spreadsheets.values.update(
        sheets.ValueRange(values: [fillUpsHeader]),
        spreadsheetId,
        'FillUps!A1',
        valueInputOption: 'USER_ENTERED',
      );
      return;
    }
    // Tabs made before v0.28 have no Vehicle column.
    final last = await api.spreadsheets.values.get(spreadsheetId, 'FillUps!P1');
    if (last.values == null) {
      await api.spreadsheets.values.update(sheets.ValueRange(values: [
        ['Vehicle'],
      ]), spreadsheetId, 'FillUps!P1', valueInputOption: 'USER_ENTERED');
    }
  }

  /// Pushes everything in the sync queue. Returns the number of rows synced.
  /// Unless [ask], it never shows the Google sign-in, only uses one already
  /// given. Two flushes at once would add rows twice, so a second joins the
  /// first.
  Future<int> flush({bool ask = true}) => _running ??= _flush(ask).whenComplete(() => _running = null);

  static Future<int>? _running;

  Future<int> _flush(bool ask) async {
    final queue = await repo.pendingSync();
    if (queue.isEmpty) return 0;
    final api = _given ?? await _api(ask: ask);
    await ensureTabs(api);

    // Read the FillUps tab once to know which IDs are already there.
    final existing = await api.spreadsheets.values.get(spreadsheetId, 'FillUps!A2:A');
    final idToRow = <String, int>{};
    final rows = existing.values ?? const [];
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].isNotEmpty) idToRow[rows[i].first.toString()] = i + 2;
    }
    final own = [for (final v in await repo.vehicles()) if (v.ownership == 'own') v]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    final names = {for (final v in await repo.vehicles()) v.id: v.name};

    // A fill-up edited five times only needs its latest state sent once.
    final latest = {for (final i in queue) (i.targetTable, i.rowId): i.seq};
    var synced = 0;
    for (final item in queue) {
      if (latest[(item.targetTable, item.rowId)] != item.seq) {
        await repo.markSynced(item.seq);
        continue;
      }
      try {
        final e = item.action == 'delete' ? null : await (repo.db.select(repo.db.energyEvents)..where((x) => x.id.equals(item.rowId))).getSingleOrNull();
        // Sheet1 has no vehicle column, so a second car's rows say whose they are.
        final other = e != null && own.isNotEmpty && e.vehicleId != own.first.id ? names[e.vehicleId] : null;
        if (item.targetTable == _sheet1) {
          if (e != null) await _appendLegacy(api, e, other);
          await repo.markSynced(item.seq);
          continue;
        }
        if (item.targetTable != 'energy_events') {
          await repo.markSynced(item.seq);
          continue;
        }
        final row = idToRow[item.rowId];
        if (item.action == 'delete') {
          if (row != null) {
            await api.spreadsheets.values.clear(sheets.ClearValuesRequest(), spreadsheetId, 'FillUps!A$row:P$row');
            idToRow.remove(item.rowId);
          }
          await repo.markSynced(item.seq);
          synced++;
          continue;
        }
        if (e == null) {
          await repo.markSynced(item.seq);
          continue;
        }
        final values = sheets.ValueRange(values: [fullRow(e, tripKm: await _tripKmFor(e), vehicle: names[e.vehicleId])]);
        if (row != null) {
          await api.spreadsheets.values.update(values, spreadsheetId, 'FillUps!A$row', valueInputOption: 'USER_ENTERED');
          await repo.markSynced(item.seq);
        } else {
          final added = await api.spreadsheets.values.append(values, spreadsheetId, 'FillUps!A1', valueInputOption: 'USER_ENTERED', insertDataOption: 'INSERT_ROWS');
          final at = RegExp(r'![A-Z]+(\d+)').firstMatch(added.updates?.updatedRange ?? '');
          if (at != null) idToRow[e.id] = int.parse(at[1]!);
          // Only fill-ups entered in the app also go on Sheet1 in the original
          // layout. Imported history (this sheet or the old Road Trip app)
          // stays off Sheet1 so "Queue all" never floods it with old rows.
          if (e.source == 'app') {
            // Its own queue item, so if this half fails it's tried again.
            final seq = await repo.swapSync(item.seq, _sheet1, e.id);
            try {
              await _appendLegacy(api, e, other);
            } catch (err) {
              await repo.markSyncFailed(seq, err.toString());
              rethrow;
            }
            await repo.markSynced(seq);
          } else {
            await repo.markSynced(item.seq);
          }
        }
        synced++;
      } catch (err) {
        await repo.markSyncFailed(item.seq, err.toString());
        rethrow;
      }
    }
    return synced;
  }

  /// Queue name for the Sheet1 half of a new fill-up.
  static const _sheet1 = 'sheet1';

  Future<void> _appendLegacy(sheets.SheetsApi api, EnergyEvent e, String? vehicle) async => api.spreadsheets.values.append(
        sheets.ValueRange(values: [legacyRow(e, tripKm: await _tripKmFor(e), vehicle: vehicle)]),
        spreadsheetId,
        'Sheet1!A1',
        valueInputOption: 'USER_ENTERED',
        insertDataOption: 'INSERT_ROWS',
      );

  static Timer? _timer;

  /// Syncs shortly, when "Sync new fill-ups" is on and something is waiting.
  /// Quiet: if there's no signal or sign-in, the queue waits for next time.
  static void schedule(Repository repo, Settings settings, {Duration delay = const Duration(seconds: 5)}) {
    final id = settings.spreadsheetId;
    if (!settings.sheetsSyncEnabled || id == null) return;
    _timer?.cancel();
    _timer = Timer(delay, () => SheetsSync(repo, id).flush(ask: false).then((_) {}, onError: (_) {}));
  }

  /// Schedules a sync whenever a fill-up is queued. Only new queue items
  /// count: a failed try also writes to the queue, and must not set off
  /// another straight away.
  static StreamSubscription<void> watch(Repository repo, Settings settings) => repo.db
      .tableUpdates(TableUpdateQuery.onTable(repo.db.syncQueue, limitUpdateKind: UpdateKind.insert))
      .listen((_) => schedule(repo, settings));

  Future<double?> _tripKmFor(EnergyEvent e) async {
    final prev = await (repo.db.select(repo.db.energyEvents)
          ..where((x) => x.vehicleId.equals(e.vehicleId) & x.kind.equals(e.kind) & x.odometerKm.isSmallerThanValue(e.odometerKm))
          ..orderBy([(x) => OrderingTerm.desc(x.odometerKm)])
          ..limit(1))
        .getSingleOrNull();
    if (prev == null) return e.tripKm;
    return e.odometerKm - prev.odometerKm;
  }
}
