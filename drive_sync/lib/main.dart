import 'package:material_ui/material_ui.dart';
import 'package:workmanager/workmanager.dart';

import 'app.dart';
import 'background.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Workmanager().initialize(driveSyncBackgroundDispatcher);
  runApp(const DriveSyncApp());
}
