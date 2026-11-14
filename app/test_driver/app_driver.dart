import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() => runZoned(
  () => integrationDriver(
    onScreenshot: (name, bytes, [args]) async {
      if (!RegExp(r'^[a-z0-9-]+$').hasMatch(name)) return false;
      final directory = Directory('../docs/app');
      await directory.create(recursive: true);
      await File('${directory.path}/$name.png').writeAsBytes(bytes);
      return bytes.isNotEmpty;
    },
    writeResponseOnFailure: true,
    responseDataCallback: (data) async {
      final report = Map<String, dynamic>.from(data ?? {})
        ..remove('screenshots');
      await File('build/native-validation.json')
          .writeAsString(const JsonEncoder.withIndent('  ').convert(report));
    },
  ),
  zoneSpecification: ZoneSpecification(
    print: (self, parent, zone, message) {
      // The extended driver otherwise prints every PNG byte in one enormous JSON line.
      if (!message.startsWith('result {')) parent.print(zone, message);
    },
  ),
);
