import 'package:flutter/material.dart';

import 'app.dart';
import 'data/database.dart';
import 'data/repository.dart';
import 'settings.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final db = AppDatabase();
  final repo = Repository(db);
  final settings = await Settings.load();
  // The saved choice can be missing after a phone reset or restore.
  final vehicle = await repo.startVehicle(settings.activeVehicleId);
  if (settings.activeVehicleId != vehicle.id) await settings.setActiveVehicleId(vehicle.id);
  runApp(MileageApp(repo: repo, settings: settings));
}
