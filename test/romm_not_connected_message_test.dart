import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';

/// NEO-312. When RomM isn't connected, game settings, the RomM browser and
/// the Achievement of the Week card said "Connect to a RomM server in
/// Settings first", but no Settings page connects RomM: its own tab does.
/// The message now points to the RomM tab, in every language.
void main() {
  const locales = <String, Map<String, dynamic>>{
    'en': appLocaleEn,
    'es': appLocaleEs,
    'pt': appLocalePt,
    'ru': appLocaleRu,
    'zh': appLocaleZh,
    'zh_Hant': appLocaleZhHant,
    'fr': appLocaleFr,
    'de': appLocaleDe,
    'it': appLocaleIt,
    'id': appLocaleId,
    'ja': appLocaleJa,
    'ko': appLocaleKo,
    'tr': appLocaleTr,
  };

  test('English points to the RomM tab', () {
    expect(
      appLocaleEn[AppLocale.rommNotConnected],
      'Connect to a RomM server in the RomM tab first',
    );
  });

  for (final MapEntry(key: code, value: map) in locales.entries) {
    test('$code: the message names the RomM tab, not Settings', () {
      final message = map[AppLocale.rommNotConnected] as String;
      final settings = map[AppLocale.settings] as String;

      expect(
        message.toLowerCase(),
        isNot(contains(settings.toLowerCase())),
        reason: 'no Settings page connects RomM',
      );
      // The server and the tab: the old wording named RomM once.
      expect(
        'RomM'.allMatches(message).length,
        2,
        reason: 'the RomM server, in the RomM tab',
      );
    });
  }
}
