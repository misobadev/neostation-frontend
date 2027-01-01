import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/screens/saves_screen/kept_copies_view.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/launch_sync.dart';
import 'package:neostation/utils/save_question_view.dart';
import 'package:neostation/utils/time_format.dart';

/// What the question "Which save do you want to use?" shows, worked out from
/// the plan, and how the times in it read.

const _card = SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2');

DateTime _at(int hour) => DateTime.utc(2026, 5, 4, hour);

RemoteSave _row({
  DateTime? time,
  String? device,
  String? name,
  int? revision,
}) => RemoteSave(
  id: 'row',
  kind: RemoteSaveKind.save,
  name: 'Alpha.srm',
  size: 1,
  serverTime: time,
  revision: revision,
  device: device,
  deviceName: name,
);

SavePlan _save({
  SyncAction action = SyncAction.ask,
  DateTime? here,
  RemoteSave? row,
  RemoteSave? fetched,
  SaveIdentity? identity,
  String suffix = '.srm',
}) => SavePlan(
  identity:
      identity ??
      GameSaveIdentity(GameKey.stem('ps2', 'Alpha'), SaveKind.save, suffix),
  kind: SyncFileKind.save,
  localRead: here == null
      ? null
      : LocalRead(md5: 'md5', size: 1, fileTime: here.millisecondsSinceEpoch),
  listedRow: row,
  fetched: fetched == null ? null : RemoteFetch(Uint8List(1), fetched),
  decision: SyncDecision(
    syncCase: SyncCase.changedOnBoth,
    action: action,
    state: null,
    status: SyncStatus.conflict,
  ),
);

SaveQuestionView _view(List<SavePlan> saves, {String? thisDevice = 'here'}) =>
    SaveQuestionView.of(
      LaunchQuestion(saves, thisDevice: thisDevice),
      gameName: 'Alpha',
    );

void main() {
  group('the question', () {
    test('about one save shows both its times', () {
      final view = _view([
        _save(
          here: _at(3),
          row: _row(time: _at(5), device: 'there', name: 'Deck'),
        ),
      ]);
      expect(view.gameName, 'Alpha');
      expect(view.deviceTime!.isAtSameMomentAs(_at(3)), isTrue);
      expect(view.serverTime, _at(5));
      expect(view.serverDevice, 'Deck');
      expect(view.coversMore, isFalse);
      expect(view.sharedCard, isFalse);
    });

    test('shows each side\'s newest among the saves that ask, in any '
        'order', () {
      final saves = [
        _save(
          here: _at(3),
          row: _row(time: _at(9), device: 'there', name: 'Deck'),
        ),
        _save(
          suffix: '.sav',
          here: _at(7),
          row: _row(time: _at(2), device: 'other', name: 'Phone'),
        ),
        // Covered by the answer, but not what is asked about.
        for (final action in SyncAction.values)
          if (action != SyncAction.ask)
            _save(
              suffix: '.${action.name}',
              action: action,
              here: _at(20),
              row: _row(time: _at(21), device: 'third', name: 'Laptop'),
            ),
      ];
      for (final order in [saves, saves.reversed.toList()]) {
        final view = _view(order);
        expect(view.deviceTime!.isAtSameMomentAs(_at(7)), isTrue);
        expect(view.serverTime, _at(9));
        expect(view.serverDevice, 'Deck');
        expect(view.coversMore, isTrue);
      }
    });

    test('makes no time up', () {
      final none = _view([_save(row: _row())]);
      expect(none.deviceTime, isNull);
      expect(none.serverTime, isNull);
      final epoch = _view([
        _save(here: DateTime.fromMillisecondsSinceEpoch(0)),
      ]);
      expect(epoch.deviceTime, isNull);
      expect(_view(const []).deviceTime, isNull);
      // One side's known time says nothing of the other's.
      expect(_view([_save(here: _at(1), row: _row())]).serverTime, isNull);
      final other = _view([
        _save(row: _row()),
        _save(
          suffix: '.sav',
          here: _at(1),
          row: _row(time: _at(2)),
        ),
      ]);
      expect(other.deviceTime, isNotNull);
      expect(other.serverTime, _at(2));
    });

    test('names another device only, and only when it is known to be '
        'one', () {
      String? named(
        String? device,
        String? name, {
        String? thisDevice = 'here',
      }) => _view([
        _save(
          row: _row(time: _at(1), device: device, name: name),
        ),
      ], thisDevice: thisDevice).serverDevice;
      expect(named('there', 'Deck'), 'Deck');
      expect(named('here', 'Deck'), isNull);
      expect(named('there', null), isNull);
      expect(named(null, 'Deck'), isNull);
      expect(named('there', 'Deck', thisDevice: null), isNull);
    });

    test('goes by the version fetched, with the writer its listing names', () {
      final listed = _row(
        time: _at(1),
        device: 'there',
        name: 'Deck',
        revision: 3,
      );
      final same = _view([
        _save(
          row: listed,
          fetched: _row(time: _at(1), revision: 3),
        ),
      ]);
      expect(same.serverDevice, 'Deck');
      final newer = _view([
        _save(
          row: listed,
          fetched: _row(time: _at(2), revision: 4),
        ),
      ]);
      expect(newer.serverTime, _at(2));
      expect(newer.serverDevice, isNull);
      final unnumbered = _view([
        _save(
          row: _row(time: _at(1), device: 'there', name: 'Deck'),
          fetched: _row(time: _at(2)),
        ),
      ]);
      expect(unnumbered.serverTime, _at(2));
      expect(unnumbered.serverDevice, isNull);
    });

    test('says when a memory card other games use is among them', () {
      expect(_view([_save(identity: _card)]).sharedCard, isTrue);
      expect(
        _view([_save(), _save(identity: _card, action: SyncAction.upload)])
            .sharedCard,
        isTrue,
      );
    });
  });

  group('a save\'s time', () {
    String text(String key) => AppLocale.en[key] as String;
    String said(DateTime time, DateTime now, {bool use12Hour = false}) =>
        formatSaveTime(time, now: now, use12Hour: use12Hour, text: text);
    final now = DateTime(2026, 3, 1, 0, 5);

    test('is today\'s or yesterday\'s by the calendar, not by 24 hours', () {
      expect(said(DateTime(2026, 3, 1, 0, 5), now), 'Today 0:05');
      expect(said(DateTime(2026, 3), now), 'Today 0:00');
      // Five minutes ago, and yesterday.
      expect(said(DateTime(2026, 2, 28, 23, 59, 59), now), 'Yesterday 23:59');
      expect(said(DateTime(2026, 2, 28), now), 'Yesterday 0:00');
      expect(said(DateTime(2026, 2, 27, 23, 59), now), '2026-02-27 23:59');
      // Almost 48 hours ago, and yesterday all the same.
      expect(
        said(DateTime(2026, 2, 28, 0, 1), DateTime(2026, 3, 1, 23, 59)),
        'Yesterday 0:01',
      );
    });

    test('crosses the turn of the year', () {
      final newYear = DateTime(2027, 1, 1, 9);
      expect(said(DateTime(2026, 12, 31, 21, 40), newYear), 'Yesterday 21:40');
      expect(said(DateTime(2026, 1, 1, 9), newYear), '2026-01-01 9:00');
    });

    test('ahead of the clock is given with its date', () {
      expect(said(DateTime(2026, 3, 1, 0, 6), now), '2026-03-01 0:06');
      expect(said(DateTime(2026, 3, 2), now), '2026-03-02 0:00');
    });

    test('follows the clock setting, in the language\'s own order', () {
      expect(
        said(DateTime(2026, 2, 28, 21, 40), now, use12Hour: true),
        'Yesterday 9:40 PM',
      );
      expect(
        formatSaveTime(
          DateTime(2026, 2, 28, 21, 40),
          now: now,
          use12Hour: true,
          text: (key) => AppLocale.ja[key] as String,
        ),
        '昨日 午後9:40',
      );
    });

    test('from the server is shown in local time', () {
      final local = DateTime(2026, 2, 28, 21, 40);
      expect(said(local.toUtc(), now.toUtc()), 'Yesterday 21:40');
    });

    test('has the date Save history writes', () {
      final time = DateTime(2026, 2, 3, 4, 5);
      expect(formatSaveDay(time), '2026-02-03');
      expect(formatKeptCopyDate(time), '2026-02-03 04:05');
      expect(formatKeptCopyDate(time, seconds: true), '2026-02-03 04:05:00');
    });
  });
}
