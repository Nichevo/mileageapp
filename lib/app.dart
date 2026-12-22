import 'dart:async';

import 'package:flutter/material.dart';

import 'data/repository.dart';
import 'settings.dart';
import 'ui/history_page.dart';
import 'ui/home_page.dart';
import 'ui/insights_page.dart';
import 'ui/more_page.dart';
import 'ui/trips_page.dart';
import 'trips/recorder.dart';
import 'sync/lifedata_sync.dart';
import 'sync/sheets_sync.dart';
import 'trips/trip_lookups.dart';
import 'platform/home_sync.dart';
import 'ui/care_page.dart';
import 'ui/fillup_form.dart';

/// Gives every page access to the repository and settings.
class AppScope extends InheritedWidget {
  final Repository repo;
  final Settings settings;
  const AppScope({super.key, required this.repo, required this.settings, required super.child});

  static AppScope of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!;

  @override
  bool updateShouldNotify(AppScope oldWidget) => false;
}

class MileageApp extends StatelessWidget {
  final Repository repo;
  final Settings settings;
  const MileageApp({super.key, required this.repo, required this.settings});

  @override
  Widget build(BuildContext context) {
    // Harbour teal, with amber for live trips and highlights.
    const teal = Color(0xFF0F5C6E);
    const amber = Color(0xFFF2A541);
    final light = ColorScheme.fromSeed(seedColor: teal).copyWith(
      primary: teal,
      onPrimary: Colors.white,
      tertiary: const Color(0xFF8A5300),
      tertiaryContainer: const Color(0xFFFFDDB0),
      onTertiaryContainer: const Color(0xFF2B1A00),
    );
    final dark = ColorScheme.fromSeed(seedColor: teal, brightness: Brightness.dark).copyWith(
      tertiary: amber,
      onTertiary: const Color(0xFF2B1A00),
    );
    return AppScope(
      repo: repo,
      settings: settings,
      child: MaterialApp(
        title: 'MileageLog',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: light,
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorScheme: dark,
          useMaterial3: true,
        ),
        // Keep every page clear of the phone's navigation bar. The strip
        // underneath matches the bottom menu's colour.
        builder: (context, child) => ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SafeArea(top: false, left: false, right: false, child: child ?? const SizedBox()),
        ),
        home: ValueListenableBuilder<String?>(
          valueListenable: settings.activeVehicle,
          builder: (context, id, _) => Shell(key: ValueKey(id)),
        ),
      ),
    );
  }
}

class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> with WidgetsBindingObserver {
  HomeSyncWatcher? _watcher;
  StreamSubscription<void>? _lifeData, _sheets;

  void _go(int tab) => setState(() => AppScope.of(context).settings.tab = tab);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _tellRecorderVehicle();
      _onOpen();
    });
  }

  /// Built again whenever the vehicle changes, so this keeps the recorder
  /// (and the trip widget's label) on the selected vehicle.
  Future<void> _tellRecorderVehicle() async {
    if (!TripRecorder.supported || !mounted) return;
    final scope = AppScope.of(context);
    final id = scope.settings.activeVehicleId;
    final v = id == null ? null : await scope.repo.vehicle(id);
    try {
      await TripRecorder.setActiveVehicle(id, v?.name);
    } catch (_) {}
  }

  @override
  void dispose() {
    _watcher?.stop();
    _lifeData?.cancel();
    _sheets?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _onOpen();
  }

  /// Opens the screen a widget or notification asked for.
  Future<void> _handleLaunchAction() async {
    final action = await HomeSync.consumeLaunchAction();
    if (action == null || !mounted) return;
    final nav = Navigator.of(context);
    nav.popUntil((r) => r.isFirst);
    switch (action) {
      case 'fillup':
        _go(0);
        nav.push(MaterialPageRoute(builder: (_) => const FillUpForm()));
      case 'trips':
        _go(2);
      case 'care':
        nav.push(MaterialPageRoute(builder: (_) => const CarCarePage()));
      default:
        _go(0);
    }
  }

  /// Saves any trips that finished while the app was closed, and handles the
  /// "Connected to your car, tap to start" notification.
  Future<void> _onOpen() async {
    if (!TripRecorder.supported || !mounted) return;
    final scope = AppScope.of(context);
    _lifeData ??= LifeDataSync.watch(scope.repo, scope.settings);
    _sheets ??= SheetsSync.watch(scope.repo, scope.settings);
    SheetsSync.schedule(scope.repo, scope.settings);
    if (_watcher == null) {
      _watcher = HomeSyncWatcher(scope.repo, scope.settings)..start();
    } else {
      _watcher!.poke(); // dates move on; refresh widgets and reminders
    }
    try {
      await _handleLaunchAction();
      await _tellRecorderVehicle();
      await TripRecorder.syncCars(scope.settings);
      await TripRecorder.ingest(scope.repo, scope.settings.activeVehicleId!, settings: scope.settings, tidy: true);
      // Trips go to LifeData once their road and weather lookups are in.
      lookUpRecentTrips(scope.repo, scope.settings).whenComplete(() => LifeDataSync.schedule(scope.repo, scope.settings, delay: const Duration(seconds: 5)));
      if (await TripRecorder.consumeStartRequest()) {
        if (mounted) _go(2);
        if (await TripRecorder.currentTripId() == null) await TripRecorder.startManual();
      }
    } catch (_) {
      // Never block the app opening on trip housekeeping.
    }
  }

  @override
  Widget build(BuildContext context) {
    final index = AppScope.of(context).settings.tab;
    final pages = const [HomePage(), HistoryPage(), TripsPage(), InsightsPage(), MorePage()];
    return Scaffold(
      body: IndexedStack(index: index, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: index,
        onDestinationSelected: (i) => _go(i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.speed_outlined), selectedIcon: Icon(Icons.speed), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.history), label: 'History'),
          NavigationDestination(icon: Icon(Icons.route_outlined), selectedIcon: Icon(Icons.route), label: 'Trips'),
          NavigationDestination(icon: Icon(Icons.insights_outlined), selectedIcon: Icon(Icons.insights), label: 'Insights'),
          NavigationDestination(icon: Icon(Icons.more_horiz), label: 'More'),
        ],
      ),
    );
  }
}
