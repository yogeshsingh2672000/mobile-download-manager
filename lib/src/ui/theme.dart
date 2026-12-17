import 'package:flutter/material.dart';

/// MDM's main color; every other color is worked out from it.
const Color mdmSeedColor = Color(0xFF5B8CFF);

ThemeData buildTheme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(seedColor: mdmSeedColor, brightness: brightness);
  return ThemeData(
    colorScheme: scheme,
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  );
}
