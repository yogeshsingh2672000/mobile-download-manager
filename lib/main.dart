import 'package:material_ui/material_ui.dart';

import 'src/app.dart';
import 'src/data/download_manager.dart';
import 'src/platform/platform_bridge.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final manager = DownloadManager(platform: PlatformBridge());
  runApp(MdmApp(manager: manager));
  manager.init();
}
