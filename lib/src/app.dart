import 'package:flutter/material.dart';

import 'ui/home_screen.dart';
import 'ui/theme.dart';

/// The MDM app: follows the phone's light or dark mode.
class MdmApp extends StatelessWidget {
  const MdmApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'MDM',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      home: const HomeScreen(),
    );
  }
}
