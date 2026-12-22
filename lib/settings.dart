import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'domain/places.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Small key/value settings. Stored in SharedPreferences, which Android backs
/// up with the app data and keeps across updates.
class Settings {
  final SharedPreferences _p;
  Settings._(this._p);

  /// The trip whose parking spot was hidden from Home.
  String? get parkedHidden => _p.getString('parkedHidden');
  Future<void> setParkedHidden(String id) => _p.setString('parkedHidden', id);

  /// Version of the light-phase counting that every trip has been recounted with.
  int get lightCountVersion => _p.getInt('lightCountVersion') ?? 1;
  Future<void> setLightCountVersion(int v) => _p.setInt('lightCountVersion', v);

  static Future<Settings> load() async => Settings._(await SharedPreferences.getInstance());

  String? get activeVehicleId => _p.getString('activeVehicleId');
  Future<void> setActiveVehicleId(String id) async {
    await _p.setString('activeVehicleId', id);
    activeVehicle.value = id;
    viewAll.value = false;
  }

  /// Changes when you switch vehicles, so the app can rebuild for it.
  late final ValueNotifier<String?> activeVehicle = ValueNotifier(activeVehicleId);

  /// Trips, History and Insights showing every vehicle at once. New
  /// fill-ups and trips still go to the active vehicle. Not saved: the app
  /// opens on one vehicle.
  final ValueNotifier<bool> viewAll = ValueNotifier(false);

  /// The bottom menu tab showing. Kept here because switching vehicle builds
  /// the pages again. Not saved: the app opens on Home.
  int tab = 0;

  // ---- backup ------------------------------------------------------------

  /// Settings that go in a backup file. Sign-ins, API keys and what has been
  /// synced stay out: they belong to this phone.
  static const _backedUp = {
    'activeVehicleId', 'spreadsheetId', 'sheetsSyncEnabled', 'pressurePsi', 'remindersEnabled', 'reminderHour', 'reminderMinute',
    'fuelReminders', 'tollReminders', 'roadLookup', 'weatherLookup', 'places', 'dismissedPlaces', 'dismissedMerges', 'vehicleCars',
    'homeRateCents', 'useGps', 'lastStation', 'lastFuelType', //
  };
  static bool _inBackup(String key) => _backedUp.contains(key) || key.startsWith('ruc_') || key.startsWith('plate_');

  Map<String, Object?> toBackup() => {for (final k in _p.getKeys()) if (_inBackup(k)) k: _p.get(k)};

  /// Brings back settings this phone doesn't have yet. Anything already set
  /// here wins. Returns how many were restored.
  Future<int> fromBackup(Map<String, Object?> saved) async {
    var n = 0;
    for (final MapEntry(:key, :value) in saved.entries) {
      if (!_inBackup(key) || key == 'activeVehicleId' || _p.containsKey(key)) continue;
      switch (value) {
        case final bool v:
          await _p.setBool(key, v);
        case final String v:
          await _p.setString(key, v);
        // JSON writes 30.0 as 30, so go by the setting, not the number.
        case final num v when key == 'homeRateCents' || key.startsWith('ruc_'):
          await _p.setDouble(key, v.toDouble());
        case final num v:
          await _p.setInt(key, v.toInt());
        case final List v:
          await _p.setStringList(key, v.cast<String>());
        default:
          continue;
      }
      n++;
    }
    return n;
  }

  String? get spreadsheetId => _p.getString('spreadsheetId');
  Future<void> setSpreadsheetId(String? id) async =>
      id == null || id.isEmpty ? await _p.remove('spreadsheetId') : await _p.setString('spreadsheetId', id);

  bool get sheetsSyncEnabled => _p.getBool('sheetsSyncEnabled') ?? false;
  Future<void> setSheetsSyncEnabled(bool v) => _p.setBool('sheetsSyncEnabled', v);

  /// Tyre pressures are stored in kPa and shown in psi unless changed.
  bool get pressurePsi => _p.getBool('pressurePsi') ?? true;
  Future<void> setPressurePsi(bool v) => _p.setBool('pressurePsi', v);

  bool get remindersEnabled => _p.getBool('remindersEnabled') ?? true;
  Future<void> setRemindersEnabled(bool v) => _p.setBool('remindersEnabled', v);

  /// Time of day reminders are shown.
  int get reminderHour => _p.getInt('reminderHour') ?? 9;
  int get reminderMinute => _p.getInt('reminderMinute') ?? 0;
  Future<void> setReminderTime(int hour, int minute) async {
    await _p.setInt('reminderHour', hour);
    await _p.setInt('reminderMinute', minute);
  }

  /// "Fuel probably getting low" reminders (needs the tank size).
  bool get fuelReminders => _p.getBool('fuelReminders') ?? true;
  Future<void> setFuelReminders(bool v) => _p.setBool('fuelReminders', v);

  /// Remind to pay after a trip on a toll road. Off when a toll account
  /// pays automatically.
  bool get tollReminders => _p.getBool('tollReminders') ?? true;
  Future<void> setTollReminders(bool v) => _p.setBool('tollReminders', v);

  /// Look up traffic lights and road types for finished trips on OpenStreetMap.
  bool get roadLookup => _p.getBool('roadLookup') ?? true;
  Future<void> setRoadLookup(bool v) => _p.setBool('roadLookup', v);

  /// Named places (Home, Work…), as JSON. Phone only.
  List<Place> get places => Place.listFromJson(_p.getString('places'));
  Future<void> setPlaces(List<Place> p) => _p.setString('places', Place.listToJson(p));
  List<String> get dismissedPlaces => _p.getStringList('dismissedPlaces') ?? const [];
  Future<void> dismissPlace(String key) => _p.setStringList('dismissedPlaces', [...dismissedPlaces, key]);

  /// Each vehicle's Bluetooth (car stereo or hands-free), by vehicle id, so
  /// a trip started by that Bluetooth goes to the right vehicle.
  Map<String, ({String address, String name})> get vehicleCars {
    final raw = _p.getString('vehicleCars');
    if (raw == null) return const {};
    final m = jsonDecode(raw) as Map<String, dynamic>;
    return {
      for (final e in m.entries) e.key: (address: (e.value as Map)['address'] as String, name: (e.value as Map)['name'] as String? ?? 'Bluetooth'),
    };
  }

  Future<void> setVehicleCar(String vehicleId, ({String address, String name})? car) async {
    final m = {
      for (final e in vehicleCars.entries)
        // One Bluetooth belongs to one vehicle.
        if (e.key != vehicleId && e.value.address.toUpperCase() != car?.address.toUpperCase()) e.key: {'address': e.value.address, 'name': e.value.name},
    };
    if (car != null) m[vehicleId] = {'address': car.address, 'name': car.name};
    await _p.setString('vehicleCars', jsonEncode(m));
  }

  /// The vehicle whose Bluetooth has this address.
  String? vehicleForCar(String? address) {
    if (address == null) return null;
    for (final e in vehicleCars.entries) {
      if (e.value.address.toUpperCase() == address.toUpperCase()) return e.key;
    }
    return null;
  }

  /// Look up weather and ground elevation for finished trips (Open-Meteo).
  bool get weatherLookup => _p.getBool('weatherLookup') ?? true;
  Future<void> setWeatherLookup(bool v) => _p.setBool('weatherLookup', v);

  /// Merge suggestions the user said no to ("earlierId+laterId").
  List<String> get dismissedMerges => _p.getStringList('dismissedMerges') ?? const [];
  Future<void> dismissMerge(String key) => _p.setStringList('dismissedMerges', [...dismissedMerges, key]);

  /// Odometer reading the road user charges licence runs to.
  double? rucUntilKm(String vehicleId) => _p.getDouble('ruc_$vehicleId');
  Future<void> setRucUntilKm(String vehicleId, double? km) async =>
      km == null ? await _p.remove('ruc_$vehicleId') : await _p.setDouble('ruc_$vehicleId', km);

  String? plateFor(String vehicleId) => _p.getString('plate_$vehicleId');
  Future<void> setPlate(String vehicleId, String? plate) async =>
      plate == null || plate.isEmpty ? await _p.remove('plate_$vehicleId') : await _p.setString('plate_$vehicleId', plate);

  /// The user's own CarJam API key for plate lookups.
  String? get carjamKey => _p.getString('carjamKey');
  Future<void> setCarjamKey(String? k) async =>
      k == null || k.trim().isEmpty ? await _p.remove('carjamKey') : await _p.setString('carjamKey', k.trim());

  /// Home electricity rate for costing home EV charges, cents per kWh.
  double get homeRateCents => _p.getDouble('homeRateCents') ?? 30;
  Future<void> setHomeRateCents(double v) => _p.setDouble('homeRateCents', v);

  bool get useGps => _p.getBool('useGps') ?? true;
  Future<void> setUseGps(bool v) => _p.setBool('useGps', v);

  String? get lastStation => _p.getString('lastStation');
  Future<void> setLastStation(String? s) async =>
      s == null ? await _p.remove('lastStation') : await _p.setString('lastStation', s);

  String? get lastFuelType => _p.getString('lastFuelType');
  Future<void> setLastFuelType(String? s) async =>
      s == null ? await _p.remove('lastFuelType') : await _p.setString('lastFuelType', s);

  DateTime? get lastBackupAt {
    final s = _p.getString('lastBackupAt');
    return s == null ? null : DateTime.tryParse(s);
  }

  Future<void> setLastBackupAt(DateTime d) => _p.setString('lastBackupAt', d.toIso8601String());

  // ---- LifeData sync (trips to Dropbox) ----------------------------------

  /// The user's own Dropbox app key. Not secret with PKCE sign-in, but kept
  /// on the phone like the other keys rather than in the code.
  String? get dropboxAppKey => _p.getString('ldAppKey');
  Future<void> setDropboxAppKey(String? k) async =>
      k == null || k.trim().isEmpty ? await _p.remove('ldAppKey') : await _p.setString('ldAppKey', k.trim());

  String? get dropboxRefreshToken => _p.getString('ldRefresh');
  String? get dropboxAccessToken => _p.getString('ldAccess');
  DateTime? get dropboxAccessExpires => DateTime.tryParse(_p.getString('ldAccessExp') ?? '');
  Future<void> setDropboxTokens({String? access, DateTime? expires, String? refresh}) async {
    access == null ? await _p.remove('ldAccess') : await _p.setString('ldAccess', access);
    expires == null ? await _p.remove('ldAccessExp') : await _p.setString('ldAccessExp', expires.toIso8601String());
    refresh == null ? await _p.remove('ldRefresh') : await _p.setString('ldRefresh', refresh);
  }

  String? get dropboxAccount => _p.getString('ldAccount');
  Future<void> setDropboxAccount(String? n) async => n == null ? await _p.remove('ldAccount') : await _p.setString('ldAccount', n);

  /// PKCE verifier between opening the Dropbox page and pasting the code.
  String? get dropboxVerifier => _p.getString('ldVerifier');
  Future<void> setDropboxVerifier(String? v) async => v == null ? await _p.remove('ldVerifier') : await _p.setString('ldVerifier', v);

  static const defaultLifeDataFolder = '/LifeData/MileageLog';
  String get lifeDataFolder => _p.getString('ldFolder') ?? defaultLifeDataFolder;
  Future<void> setLifeDataFolder(String f) => _p.setString('ldFolder', f);

  bool get lifeDataEnabled => _p.getBool('ldEnabled') ?? false;
  Future<void> setLifeDataEnabled(bool v) => _p.setBool('ldEnabled', v);

  /// Send the GPS route of each trip, not just its ends and stops.
  bool get lifeDataTrack => _p.getBool('ldTrack') ?? true;
  Future<void> setLifeDataTrack(bool v) => _p.setBool('ldTrack', v);

  /// What has been written to Dropbox (LifeDataState as JSON).
  String? get lifeDataState => _p.getString('ldState');
  Future<void> setLifeDataState(String? s) async => s == null ? await _p.remove('ldState') : await _p.setString('ldState', s);

  /// Identifies this install in the files, in case two phones write.
  String get lifeDataInstance {
    final v = _p.getString('ldInstance');
    if (v != null) return v;
    final n = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    _p.setString('ldInstance', n);
    return n;
  }

  DateTime? get lifeDataLastSync => DateTime.tryParse(_p.getString('ldLast') ?? '');
  String? get lifeDataLastError => _p.getString('ldError');
  Future<void> setLifeDataResult({DateTime? at, String? error}) async {
    if (at != null) await _p.setString('ldLast', at.toIso8601String());
    error == null ? await _p.remove('ldError') : await _p.setString('ldError', error);
  }

  /// Turns a pasted Google Sheets URL or bare ID into the ID.
  static String? spreadsheetIdFrom(String text) {
    final t = text.trim();
    final m = RegExp(r'/spreadsheets/d/([A-Za-z0-9_-]{20,})').firstMatch(t);
    if (m != null) return m[1];
    if (RegExp(r'^[A-Za-z0-9_-]{20,}$').hasMatch(t)) return t;
    return null;
  }
}
