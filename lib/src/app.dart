import 'package:material_ui/material_ui.dart';

import 'data/download_manager.dart';
import 'ui/home_screen.dart';
import 'ui/scope.dart';
import 'ui/theme.dart';

/// The MDM app.
class MdmApp extends StatelessWidget {
  const MdmApp({super.key, required this.manager});

  final DownloadManager manager;

  @override
  Widget build(BuildContext context) {
    return ManagerScope(
      manager: manager,
      child: ListenableBuilder(
        listenable: manager,
        builder: (context, _) => MaterialApp(
          title: 'MDM',
          debugShowCheckedModeBanner: false,
          themeMode: themeModeOf(manager.settings.theme),
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          home: const HomeScreen(),
        ),
      ),
    );
  }
}
