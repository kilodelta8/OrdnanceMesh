/// @file main.dart
/// @brief OrdnanceMesh entry point and root scaffold (v0.2.0).
/// @details Boots settings + SQLite first (both are quick and local), then hands
///          a single [AppController] to the tabs. Night-vision theming is driven
///          by the persisted setting so it survives restarts.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:material_ui/material_ui.dart';

import 'screens/chat_screen.dart';
import 'screens/connection_screen.dart';
import 'screens/map_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/telemetry_screen.dart';
import 'services/app_controller.dart';
import 'services/database_service.dart';
import 'services/settings_service.dart';

/// @brief Program entry.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await SettingsService.load();
  final db = await DatabaseService.open();
  final app = AppController(settings, db);
  runApp(OrdnanceMeshApp(app: app));
  await app.init();
}

/// @brief Root widget.
class OrdnanceMeshApp extends StatefulWidget {
  /// @param app Shared controller.
  const OrdnanceMeshApp({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  @override
  State<OrdnanceMeshApp> createState() => _OrdnanceMeshAppState();
}

class _OrdnanceMeshAppState extends State<OrdnanceMeshApp> {
  int _tab = 1;

  /// @brief Build the theme; night vision uses only dim reds.
  /// @param night True for red-light mode.
  /// @return Theme data.
  ThemeData _theme(bool night) {
    if (night) {
      return ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF0A0000),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFB71C1C),
          secondary: Color(0xFFD32F2F),
          surface: Color(0xFF160404),
          onSurface: Color(0xFFFF6659),
        ),
      );
    }
    return ThemeData(
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2E5A4C), brightness: Brightness.dark),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.app,
      builder: (context, _) {
        final app = widget.app;
        final screens = [
          ChatScreen(app: app),
          MapScreen(app: app),
          ConnectionScreen(app: app),
          TelemetryScreen(app: app),
          SettingsScreen(app: app),
        ];
        final link = app.active;
        return MaterialApp(
          title: 'OrdnanceMesh',
          theme: _theme(app.settings.nightVision),
          home: Scaffold(
            appBar: AppBar(
              title: const Text('OrdnanceMesh'),
              actions: [
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Chip(
                    avatar: Icon(Icons.circle, size: 12, color: link != null ? Colors.greenAccent : Colors.redAccent),
                    label: Text(link?.kind.label ?? 'NO LINK'),
                  ),
                ),
              ],
            ),
            body: IndexedStack(index: _tab, children: screens),
            bottomNavigationBar: NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: (i) => setState(() => _tab = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.forum), label: 'Chat'),
                NavigationDestination(icon: Icon(Icons.map), label: 'Map'),
                NavigationDestination(icon: Icon(Icons.settings_input_antenna), label: 'Link'),
                NavigationDestination(icon: Icon(Icons.sensors), label: 'Relay'),
                NavigationDestination(icon: Icon(Icons.tune), label: 'Settings'),
              ],
            ),
          ),
        );
      },
    );
  }
}
