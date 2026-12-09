import 'dart:io';

import 'package:flutter/services.dart';

import '../services/logger_service.dart';

typedef XboxTitleInfo = ({String titleId, String? titleName});

class XboxTitleInfoExtractor {
  XboxTitleInfoExtractor._();

  static const _channel = MethodChannel('com.neogamelab.neostation/game');
  static final _log = LoggerService.instance;

  static Future<XboxTitleInfo?> extract(String uri) async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'extractXboxTitleInfo',
        {'uri': uri},
      );
      final titleId = raw?['titleId']?.toString();
      if (!isValidTitleId(titleId)) return null;
      return (titleId: titleId!, titleName: raw?['titleName']?.toString());
    } on PlatformException catch (e) {
      _log.w('Could not extract Xbox title ID from $uri: ${e.message}');
      return null;
    }
  }

  static bool isValidTitleId(String? id) =>
      id != null && RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(id);
}
