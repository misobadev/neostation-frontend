import 'log_redaction.dart';

/// The most characters of a device's name shown.
const int _maxShownDeviceName = 40;

/// Characters that turn the direction of the text after them, or show nothing.
final RegExp _unseen = RegExp(
  r'[\u00ad\u061c\u115f\u1160\u180e\u200b\u200e\u200f\u202a-\u202e'
  r'\u2060-\u2069\u2800\u3164\ufeff\uffa0\u{e0000}-\u{e007f}]',
  unicode: true,
);

/// The joiners some scripts and emoji need, which show nothing by themselves.
final RegExp _joiners = RegExp(r'[\u200c\u200d\ufe00-\ufe0f]');

/// [value], a device's name as a server gave it, as a name to show: one line
/// of at most [_maxShownDeviceName] characters, or null when there is nothing
/// to show. Its owner may have typed anything.
String? shownDeviceName(Object? value) {
  if (value is! String) return null;
  final name = oneLine(value)
      .replaceAll(_unseen, '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (name.replaceAll(_joiners, '').trim().isEmpty) return null;
  if (name.runes.length <= _maxShownDeviceName) return name;
  final cut = String.fromCharCodes(name.runes.take(_maxShownDeviceName - 1));
  return '${cut.trimRight()}…';
}
