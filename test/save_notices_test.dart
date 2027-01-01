import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/launch_sync.dart';
import 'package:neostation/utils/save_notices.dart';

import 'support/engine_scenario_fakes.dart';
import 'support/folder_pass_fakes.dart';

/// What the bell says after a pass of the save sync engine: the kind of notice
/// for each thing that can happen to a save, then the entries themselves, from
/// real passes on the engine's fakes.

final _game = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes'],
);
final _srm = GameSaveIdentity(_game.key, SaveKind.save, '.srm');
final _state = GameSaveIdentity(_game.key, SaveKind.state, '.state');
const _card = SharedCardIdentity('nes', retroArchCardHome, 'mcd001.ps2');

GameNoticeScope _scope({String gameName = 'Alpha'}) =>
    GameNoticeScope(_game.key, gameName: gameName, systemName: 'The System');

SaveRunResult _ran(
  SaveRunOutcome outcome, {
  SaveIdentity? identity,
  SyncAction action = SyncAction.none,
  SyncStatus status = SyncStatus.conflict,
  SyncRecordState? state = SyncRecordState.synced,
  SyncCase syncCase = SyncCase.changedOnBoth,
  bool decisionBell = true,
  bool? bell,
  List<SaveRunNote> notes = const [],
  bool notOnServer = false,
}) => SaveRunResult(
  identity: identity ?? _srm,
  kind: SyncFileKind.save,
  outcome: outcome,
  notes: notes,
  notOnServer: notOnServer,
  bell: bell ?? decisionBell,
  decision: SyncDecision(
    syncCase: syncCase,
    action: action,
    state: state,
    status: status,
    bell: decisionBell,
  ),
);

/// A save the run never got to, or whose plan said nothing.
SaveRunResult _undecided(SaveRunNote note, {SaveIdentity? identity}) =>
    SaveRunResult(
      identity: identity ?? _srm,
      kind: SyncFileKind.save,
      outcome: SaveRunOutcome.didNotSync,
      notes: [note],
    );

SaveRunResult _inSync([SaveIdentity? identity]) => _ran(
  SaveRunOutcome.nothing,
  identity: identity,
  status: SyncStatus.inSync,
  syncCase: SyncCase.inSync,
  decisionBell: false,
);

SaveRunResult _waiting([SaveIdentity? identity]) => _ran(
  SaveRunOutcome.waiting,
  identity: identity,
  action: SyncAction.waitForLaunch,
  state: SyncRecordState.conflictWaiting,
);

GamePassResult _pass(
  List<SaveRunResult> saves, {
  SyncMoment moment = SyncMoment.returnOrClose,
  GamePassRefusal? refusal,
}) => GamePassResult(moment: moment, saves: saves, refusal: refusal);

LaunchQuestion about(List<SaveIdentity> saves) => LaunchQuestion([
  for (final identity in saves)
    SavePlan(identity: identity, kind: SyncFileKind.save),
]);

void main() {
  final bell = GlobalNotificationService();

  setUp(() {
    bell.notifier.value = [];
    resetFolderReminders();
  });

  String en(SaveNoticeKind kind) => AppLocale.en[kind.textKey] as String;

  List<(String?, String)> shown() => [
    for (final entry in bell.notifier.value) (entry.title, entry.message),
  ];

  group('the kind', () {
    SaveNoticeKind? kindOf(
      SaveRunResult save, {
      SyncMoment moment = SyncMoment.returnOrClose,
      PlayerChoice choice = PlayerChoice.none,
      bool asked = false,
    }) => saveNoticeOf(save, moment: moment, choice: choice, asked: asked);

    test('of every outcome that rings, on return', () {
      expect(
        {
          for (final outcome in SaveRunOutcome.values)
            outcome: kindOf(_ran(outcome)),
        },
        {
          SaveRunOutcome.uploaded: SaveNoticeKind.uploadedOnReturn,
          SaveRunOutcome.uploadedAsNew: SaveNoticeKind.uploadedOnReturn,
          SaveRunOutcome.reset: SaveNoticeKind.downloadIgnored,
          SaveRunOutcome.waiting: SaveNoticeKind.waitsForLaunch,
          SaveRunOutcome.recorded: SaveNoticeKind.waitsForLaunch,
          // Never on return; at a launch it is the server's save taken.
          SaveRunOutcome.downloaded: SaveNoticeKind.serverSaveTaken,
          SaveRunOutcome.nothing: null,
          SaveRunOutcome.adopted: null,
          SaveRunOutcome.dropped: null,
          SaveRunOutcome.left: null,
          SaveRunOutcome.didNotSync: null,
        },
      );
    });

    test('of what no decision rang the bell for is none', () {
      for (final outcome in SaveRunOutcome.values) {
        // A reset always rings: the decision's bell can't be false.
        if (outcome == SaveRunOutcome.reset) continue;
        for (final choice in PlayerChoice.values) {
          expect(
            kindOf(_ran(outcome, decisionBell: false), choice: choice),
            isNull,
            reason: '${outcome.name}, ${choice.name}',
          );
        }
      }
    });

    test('of a launch goes by the choice', () {
      expect(
        {
          for (final choice in PlayerChoice.values)
            choice: kindOf(
              _ran(SaveRunOutcome.downloaded, action: SyncAction.download),
              moment: SyncMoment.launch,
              choice: choice,
            ),
        },
        {
          PlayerChoice.none: SaveNoticeKind.serverSaveTaken,
          PlayerChoice.server: SaveNoticeKind.serverSaveChosen,
          // No download follows this device's choice.
          PlayerChoice.thisDevice: SaveNoticeKind.serverSaveTaken,
        },
      );
      expect(
        kindOf(
          _ran(SaveRunOutcome.uploaded, action: SyncAction.upload),
          moment: SyncMoment.launch,
          choice: PlayerChoice.thisDevice,
        ),
        SaveNoticeKind.deviceSaveChosen,
      );
    });

    test('of a folder\'s pass has its own words, and a file that waits is '
        'said at every pass', () {
      SaveNoticeKind? inFolder(SaveRunResult save) =>
          kindOf(save, moment: SyncMoment.folderPass);
      expect(
        inFolder(_ran(SaveRunOutcome.downloaded, action: SyncAction.download)),
        SaveNoticeKind.serverSaveTakenInFolder,
      );
      expect(
        inFolder(_ran(SaveRunOutcome.waiting, decisionBell: false)),
        SaveNoticeKind.folderSaveDiffers,
      );
      expect(
        inFolder(
          _ran(SaveRunOutcome.waiting, notes: [SaveRunNote.uploadFailed]),
        ),
        isNull,
      );
    });

    test('of a save replaced whose record couldn\'t be written is as ever', () {
      SaveRunResult unrecorded(SaveRunOutcome outcome, SyncAction action) =>
          _ran(
            outcome,
            action: action,
            bell: false,
            notes: [SaveRunNote.recordWriteFailed],
          );
      expect(
        kindOf(
          unrecorded(SaveRunOutcome.downloaded, SyncAction.download),
          moment: SyncMoment.launch,
          choice: PlayerChoice.server,
        ),
        SaveNoticeKind.serverSaveChosen,
      );
      expect(
        kindOf(unrecorded(SaveRunOutcome.uploaded, SyncAction.upload)),
        SaveNoticeKind.uploadedOnReturn,
      );
    });

    test('of an ignored download says what comes of it', () {
      for (final moment in [SyncMoment.launch, SyncMoment.folderPass]) {
        expect(
          kindOf(
            _ran(
              SaveRunOutcome.downloaded,
              action: SyncAction.resetThenDownload,
            ),
            moment: moment,
          ),
          SaveNoticeKind.ignoredThenDownloaded,
        );
      }
      expect(
        kindOf(
          _ran(
            SaveRunOutcome.reset,
            action: SyncAction.resetThenDownload,
            notes: [SaveRunNote.fetchFailed],
          ),
          moment: SyncMoment.launch,
        ),
        SaveNoticeKind.downloadIgnored,
      );
      expect(
        kindOf(_ran(SaveRunOutcome.reset, notOnServer: true)),
        SaveNoticeKind.ignoredNotOnServer,
      );
    });

    test('of a save that waits only to go up is none', () {
      for (final note in [SaveRunNote.uploadFailed, SaveRunNote.stillWriting]) {
        expect(kindOf(_ran(SaveRunOutcome.waiting, notes: [note])), isNull);
      }
    });

    test('is every one there is, among all that can happen', () {
      final kinds = {
        for (final outcome in SaveRunOutcome.values)
          for (final action in SyncAction.values)
            for (final moment in SyncMoment.values)
              for (final choice in PlayerChoice.values)
                for (final notOnServer in [true, false])
                  ?kindOf(
                    _ran(outcome, action: action, notOnServer: notOnServer),
                    moment: moment,
                    choice: choice,
                  ),
      };
      expect(kinds, SaveNoticeKind.values.toSet());
    });

    group('of this device\'s choice', () {
      SaveNoticeKind? chosen(SaveRunResult save) => kindOf(
        save,
        moment: SyncMoment.launch,
        choice: PlayerChoice.thisDevice,
      );

      test('says when the save didn\'t go up', () {
        for (final action in [
          SyncAction.upload,
          SyncAction.uploadAsNew,
          SyncAction.ask,
          SyncAction.fetch,
        ]) {
          for (final outcome in [
            SaveRunOutcome.didNotSync,
            SaveRunOutcome.left,
            SaveRunOutcome.waiting,
          ]) {
            expect(
              chosen(
                _ran(
                  outcome,
                  action: action,
                  notes: [SaveRunNote.uploadFailed],
                ),
              ),
              SaveNoticeKind.choiceNotSynced,
              reason: '${action.name}, ${outcome.name}',
            );
          }
        }
        for (final note in [SaveRunNote.refused, SaveRunNote.stopped]) {
          expect(
            kindOf(
              _undecided(note),
              moment: SyncMoment.launch,
              choice: PlayerChoice.thisDevice,
              asked: true,
            ),
            SaveNoticeKind.choiceNotSynced,
          );
        }
      });

      test('says nothing of a save it doesn\'t cover', () {
        for (final note in [
          SaveRunNote.notPlanned,
          SaveRunNote.refused,
          SaveRunNote.stopped,
        ]) {
          expect(chosen(_undecided(note)), isNull, reason: note.name);
        }
        expect(
          chosen(_ran(SaveRunOutcome.didNotSync, action: SyncAction.adopt)),
          isNull,
        );
      });
    });

    test('of the server\'s choice not synced is none: the launch asks', () {
      for (final save in [
        _ran(SaveRunOutcome.didNotSync, action: SyncAction.download),
        _undecided(SaveRunNote.stopped),
      ]) {
        expect(
          kindOf(save, moment: SyncMoment.launch, choice: PlayerChoice.server),
          isNull,
        );
      }
    });
  });

  group('the choice was synced', () {
    bool synced(
      List<SaveRunResult> saves,
      List<SaveIdentity> asked, [
      PlayerChoice choice = PlayerChoice.server,
    ]) => choiceMissedBy(_pass(saves), about(asked), choice).isEmpty;

    test('when each save it covers was done as decided', () {
      const done = {
        SaveRunOutcome.nothing,
        SaveRunOutcome.downloaded,
        SaveRunOutcome.uploaded,
        SaveRunOutcome.uploadedAsNew,
        SaveRunOutcome.adopted,
        SaveRunOutcome.recorded,
        SaveRunOutcome.reset,
        SaveRunOutcome.dropped,
      };
      for (final outcome in SaveRunOutcome.values) {
        for (final (choice, action) in [
          (PlayerChoice.server, SyncAction.download),
          (PlayerChoice.thisDevice, SyncAction.upload),
          (PlayerChoice.thisDevice, SyncAction.uploadAsNew),
          (PlayerChoice.server, SyncAction.ask),
          (PlayerChoice.thisDevice, SyncAction.fetch),
        ]) {
          expect(
            synced([_ran(outcome, action: action)], [_srm], choice),
            done.contains(outcome),
            reason: '${outcome.name}, ${action.name}',
          );
        }
      }
    });

    test('when nothing of a save was to move, as one that is on the server '
        'only', () {
      for (final choice in [PlayerChoice.thisDevice, PlayerChoice.server]) {
        final left = _ran(SaveRunOutcome.didNotSync);
        expect(synced([left], [_srm], choice), isTrue);
        expect(
          saveNoticeOf(
            left,
            moment: SyncMoment.launch,
            choice: choice,
            asked: true,
          ),
          isNull,
        );
      }
    });

    test('whatever came of the saves it doesn\'t cover', () {
      final saves = [
        _ran(SaveRunOutcome.downloaded, action: SyncAction.download),
        _ran(
          SaveRunOutcome.didNotSync,
          identity: _state,
          action: SyncAction.download,
        ),
      ];
      expect(synced(saves, [_srm]), isTrue);
      expect(
        choiceMissedBy(
          _pass(saves),
          about([_srm, _state]),
          PlayerChoice.server,
        ),
        [_state],
      );
    });

    test('not when a save is missing, or its second download didn\'t land', () {
      expect(synced(const [], [_srm]), isFalse);
      expect(synced([_undecided(SaveRunNote.stopped)], [_srm]), isFalse);
      expect(
        synced(
          [_ran(SaveRunOutcome.reset, action: SyncAction.resetThenDownload)],
          [_srm],
        ),
        isFalse,
      );
    });

    test('even when only its record couldn\'t be written', () {
      expect(
        synced(
          [
            _ran(
              SaveRunOutcome.downloaded,
              notes: [SaveRunNote.recordWriteFailed],
            ),
          ],
          [_srm],
        ),
        isTrue,
      );
    });
  });

  group('the entries', () {
    test('are one per game and kind, not per file', () {
      final pass = _pass([_waiting(), _waiting(_state)]);
      showSaveNotices(pass, scope: _scope());
      showSaveNotices(pass, scope: _scope());
      expect(shown(), [('Alpha', en(SaveNoticeKind.waitsForLaunch))]);
    });

    test('of a shared card are the card\'s, whichever game\'s pass', () {
      final beta = GameKey.stem('nes', 'Beta');
      showSaveNotices(_pass([_waiting(_card)]), scope: _scope());
      expect(shown(), [
        (
          'The System',
          '${en(SaveNoticeKind.waitsForLaunch)} '
              '${AppLocale.en[AppLocale.keptCopySharedCard]}',
        ),
      ]);
      // Another game's launch settles it.
      showSaveNotices(
        _pass([_inSync(_card)], moment: SyncMoment.launch),
        scope: GameNoticeScope(
          beta,
          gameName: 'Beta',
          systemName: 'The System',
        ),
      );
      expect(shown(), isEmpty);
    });

    test('of a card and of its game are apart', () {
      showSaveNotices(_pass([_waiting(), _waiting(_card)]), scope: _scope());
      expect(shown().map((e) => e.$1), ['Alpha', 'The System']);
      showSaveNotices(_pass([_inSync(), _waiting(_card)]), scope: _scope());
      expect(shown().map((e) => e.$1), ['The System']);
    });

    test('name no file, no path and no game in their ids', () {
      showSaveNotices(_pass([_waiting(), _waiting(_card)]), scope: _scope());
      showSaveNotices(
        _pass([
          _waiting(const FolderFileIdentity('emu', 'card/secret.gci')),
        ], moment: SyncMoment.folderPass),
        scope: const FolderNoticeScope('/home/player/saves', name: 'Emu'),
      );
      expect(bell.notifier.value, hasLength(3));
      for (final entry in bell.notifier.value) {
        final said = '${entry.id} ${entry.message}'.toLowerCase();
        for (final name in ['alpha', 'mcd001', 'secret', 'player', '/']) {
          expect(said, isNot(contains(name)));
        }
      }
    });

    group('that a save waits', () {
      setUp(() {
        showSaveNotices(_pass([_waiting()]), scope: _scope());
        expect(shown(), hasLength(1));
      });

      test('goes once nothing waits', () {
        showSaveNotices(_pass([_inSync()]), scope: _scope());
        expect(shown(), isEmpty);
      });

      test('goes when the game has no save left', () {
        showSaveNotices(_pass(const []), scope: _scope());
        expect(shown(), isEmpty);
      });

      test('stays after a pass that failed or was held back', () {
        for (final refusal in GamePassRefusal.values) {
          showSaveNotices(_pass(const [], refusal: refusal), scope: _scope());
          expect(shown(), hasLength(1), reason: refusal.name);
        }
      });

      test('stays while a save of the game couldn\'t be told', () {
        showSaveNotices(
          _pass([_inSync(), _undecided(SaveRunNote.notPlanned)]),
          scope: _scope(),
        );
        expect(shown(), hasLength(1));
      });

      test('stays while a save waits, though the bell has rung', () {
        showSaveNotices(
          _pass([
            _inSync(_state),
            _ran(
              SaveRunOutcome.waiting,
              state: SyncRecordState.conflictWaiting,
              decisionBell: false,
            ),
          ]),
          scope: _scope(),
        );
        expect(shown(), hasLength(1));
      });

      for (final state in SyncRecordState.values) {
        final waits =
            state == SyncRecordState.conflictWaiting ||
            state == SyncRecordState.goneHereTold;
        test('${waits ? 'stays' : 'goes'} with a record left at '
            '${state.name}', () {
          showSaveNotices(
            _pass([
              _ran(
                SaveRunOutcome.nothing,
                status: SyncStatus.unknown,
                state: state,
                decisionBell: false,
              ),
            ]),
            scope: _scope(),
          );
          expect(shown(), hasLength(waits ? 1 : 0));
        });
      }

      test('is another game\'s to leave alone', () {
        showSaveNotices(
          _pass(const []),
          scope: GameNoticeScope(
            GameKey.stem('nes', 'Beta'),
            gameName: 'Beta',
            systemName: 'The System',
          ),
        );
        expect(shown(), hasLength(1));
      });
    });

    group('that this device\'s choice wasn\'t synced', () {
      final missed = _ran(
        SaveRunOutcome.waiting,
        action: SyncAction.upload,
        notes: [SaveRunNote.uploadFailed],
      );
      final entry = ('Alpha', en(SaveNoticeKind.choiceNotSynced));

      final uploaded = _ran(SaveRunOutcome.uploaded, action: SyncAction.upload);
      final wentUp = ('Alpha', en(SaveNoticeKind.deviceSaveChosen));

      void launched(
        List<SaveRunResult> saves, {
        List<SaveIdentity> asked = const [],
        GamePassRefusal? refusal,
      }) => showSaveNotices(
        _pass(saves, moment: SyncMoment.launch, refusal: refusal),
        scope: _scope(),
        choice: PlayerChoice.thisDevice,
        question: about(asked),
      );

      test('comes without the word that some of it went up', () {
        launched([
          _ran(
            SaveRunOutcome.uploaded,
            action: SyncAction.upload,
            identity: _state,
          ),
          missed,
        ]);
        expect(shown(), [entry]);
      });

      test('is one with the launch\'s own, and goes once all went up', () {
        reportChoiceNotSynced(
          [_srm],
          gameName: 'Alpha',
          systemName: 'The System',
        );
        expect(shown(), [entry]);
        launched([missed]);
        expect(shown(), [entry]);
        // Still not up: it stays.
        showSaveNotices(
          _pass([
            _ran(
              SaveRunOutcome.waiting,
              state: SyncRecordState.synced,
              notes: [SaveRunNote.uploadFailed],
              decisionBell: false,
            ),
          ]),
          scope: _scope(),
        );
        expect(shown(), [entry]);
        showSaveNotices(_pass([_inSync()]), scope: _scope());
        expect(shown(), isEmpty);
      });

      test('is a card\'s only when the choice covered no save of the game', () {
        void report(List<SaveIdentity> saves) => reportChoiceNotSynced(
          saves,
          gameName: 'Alpha',
          systemName: 'The System',
        );
        report([_card, _srm]);
        report([_srm, _card]);
        expect(shown(), [entry]);
        report([_card]);
        expect(shown().last.$1, 'The System');
        expect(shown(), hasLength(2));
      });

      test('is the launch\'s and the pass\'s same word, when only the card '
          'didn\'t go up', () {
        final saves = [
          uploaded,
          _ran(
            SaveRunOutcome.waiting,
            identity: _card,
            action: SyncAction.upload,
            notes: [SaveRunNote.uploadFailed],
          ),
        ];
        launched(saves, asked: [_srm, _card]);
        final said = shown();
        expect(said, hasLength(2));
        expect(said.first, wentUp);
        expect(said.last.$1, 'The System');

        reportChoiceNotSynced(
          choiceMissedBy(
            _pass(saves),
            about([_srm, _card]),
            PlayerChoice.thisDevice,
          ),
          gameName: 'Alpha',
          systemName: 'The System',
        );
        expect(shown(), said);
      });

      test('goes when a run the launch didn\'t wait for got it up after all, '
          'whatever the game\'s other saves say', () {
        for (final other in [
          _ran(
            SaveRunOutcome.nothing,
            identity: _state,
            status: SyncStatus.unknown,
            decisionBell: false,
          ),
          _undecided(SaveRunNote.stopped, identity: _state),
          _waiting(_state),
        ]) {
          bell.notifier.value = [];
          reportChoiceNotSynced(
            [_srm, _card],
            gameName: 'Alpha',
            systemName: 'The System',
          );
          expect(shown(), [entry]);
          launched(
            [
              uploaded,
              other,
              _ran(
                SaveRunOutcome.waiting,
                identity: _card,
                action: SyncAction.upload,
                notes: [SaveRunNote.uploadFailed],
              ),
            ],
            asked: [_srm, _card],
          );
          expect(shown(), isNot(contains(entry)));
          expect(shown(), contains(wentUp));
          expect(shown().last.$1, 'The System');
        }
      });

      test('is not said of what went up, when the run stopped after it', () {
        launched(
          [
            _ran(
              SaveRunOutcome.uploaded,
              action: SyncAction.upload,
              notes: [SaveRunNote.recordWriteFailed],
              bell: false,
            ),
            _undecided(SaveRunNote.stopped, identity: _state),
          ],
          asked: [_srm],
        );
        expect(shown(), [wentUp]);
      });

      test('is said of a refused pass for what was asked about alone', () {
        launched(
          [
            _undecided(SaveRunNote.refused),
            _undecided(SaveRunNote.refused, identity: _card),
          ],
          asked: [_srm],
          refusal: GamePassRefusal.held,
        );
        expect(shown(), [entry]);
      });

      test('stays while a save may still have to go up', () {
        launched([missed]);
        for (final (status, state) in [
          (SyncStatus.uploadDue, SyncRecordState.synced),
          (SyncStatus.unknown, SyncRecordState.synced),
          (SyncStatus.inSync, SyncRecordState.uploadWaiting),
        ]) {
          showSaveNotices(
            _pass([
              _ran(
                SaveRunOutcome.nothing,
                status: status,
                state: state,
                decisionBell: false,
              ),
            ]),
            scope: _scope(),
          );
          expect(shown(), [entry], reason: '${status.name}, ${state.name}');
        }
      });
    });

    group('of a folder', () {
      const file = FolderFileIdentity('emu', 'a.gci');
      void folderPass(List<SaveRunResult> saves, {String folder = 'a'}) =>
          showSaveNotices(
            _pass(saves, moment: SyncMoment.folderPass),
            scope: FolderNoticeScope(folder, name: 'Emu'),
          );
      // It has waited since before the app started: no bell.
      final waits = _ran(
        SaveRunOutcome.waiting,
        identity: file,
        state: SyncRecordState.conflictWaiting,
        decisionBell: false,
      );

      test('remind once per folder and start of the app', () {
        folderPass([waits]);
        expect(shown(), [('Emu', en(SaveNoticeKind.folderSaveDiffers))]);
        bell.dismiss();
        folderPass([waits]);
        expect(shown(), isEmpty);
        folderPass([waits], folder: 'b');
        expect(shown(), hasLength(1));
        bell.dismiss();
        resetFolderReminders();
        folderPass([waits]);
        expect(shown(), hasLength(1));
      });

      test('stay as they are while it waits, and go once settled', () {
        folderPass([waits]);
        folderPass([waits]);
        expect(shown(), hasLength(1));
        folderPass([_inSync(file)]);
        expect(shown(), isEmpty);
      });
    });
  });

  group('from real passes', () {
    const place = RommGameRef(1);
    List<int> b(String text) => utf8.encode(text);

    for (final kind in ServerKind.values) {
      /// Two devices in sync on `saves/Alpha.srm`.
      Future<(SimulatedDevice, SimulatedDevice)> devices() async {
        final versions = SaveVersions();
        final server = ScenarioServer.of(kind, versions: versions)
          ..addGame(place);
        SimulatedDevice device(String name) => SimulatedDevice.on(
          server,
          kind,
          name: name,
          places: ScenarioPlaces([place]),
          game: _game,
          versions: versions,
        );
        final a = device('A');
        final c = device('B');
        await a.play('saves/Alpha.srm', b('base'));
        await a.launch();
        await a.close();
        await c.launch();
        await c.close();
        return (a, c);
      }

      void show(ScenarioStep step, [PlayerChoice? choice]) => showSaveNotices(
        step.result,
        scope: _scope(),
        choice: choice ?? PlayerChoice.none,
      );

      group('on ${kind.label}:', () {
        test('played offline on both, it waits, and a launch\'s choice ends '
            'that', () async {
          for (final (choice, kindShown) in [
            (PlayerChoice.server, SaveNoticeKind.serverSaveChosen),
            (PlayerChoice.thisDevice, SaveNoticeKind.deviceSaveChosen),
          ]) {
            bell.notifier.value = [];
            final (a, c) = await devices();
            await a.play('saves/Alpha.srm', b('on A'));
            await a.close();
            await c.play('saves/Alpha.srm', b('on B'));
            show(await c.close());
            expect(shown(), [('Alpha', en(SaveNoticeKind.waitsForLaunch))]);
            show(await c.sweep());
            expect(shown(), hasLength(1));

            show(await c.launch(choice: choice), choice);
            expect(shown(), [('Alpha', en(kindShown))]);
          }
        });

        test('changed on the server while it was played', () async {
          final (a, c) = await devices();
          await c.launch();
          await a.play('saves/Alpha.srm', b('on A'));
          await a.close();
          await c.play('saves/Alpha.srm', b('on B'));
          show(await c.close());
          expect(shown(), [('Alpha', en(SaveNoticeKind.uploadedOnReturn))]);
        });

        test('met for the first time with other content', () async {
          final (_, c) = await devices();
          c.forgetRecords();
          await c.play('saves/Alpha.srm', b('blank'));
          show(await c.launch());
          expect(shown(), [('Alpha', en(SaveNoticeKind.serverSaveTaken))]);
        });

        test('an ordinary day rings nothing', () async {
          final (a, c) = await devices();
          await a.play('saves/Alpha.srm', b('on A'));
          show(await a.close());
          show(await c.launch());
          show(await c.close());
          expect(shown(), isEmpty);
        });
      });
    }

    test('of a folder whose file changed on both sides', () async {
      final rig = FolderRig();
      addTearDown(rig.dispose);
      final row = rig.row('GZLE.gci', b('one'));
      rig.local('GZLE.gci', b('two'));
      await rig.synced('GZLE.gci', row, b('one'));
      rig.server.write(row, b('three'));
      const scope = FolderNoticeScope(folderRoot, name: 'Dolphin');

      // The first pass was before this start of the app.
      await rig.pass();
      showSaveNotices(await rig.pass(), scope: scope);
      expect(shown(), [('Dolphin', en(SaveNoticeKind.folderSaveDiffers))]);
      showSaveNotices(await rig.pass(), scope: scope);
      expect(shown(), hasLength(1));
      // Made the same by hand.
      rig.local('GZLE.gci', b('three'));
      showSaveNotices(await rig.pass(), scope: scope);
      expect(shown(), isEmpty);
    });
  });

  group('the words', () {
    const languages = {
      'de': AppLocale.de,
      'en': AppLocale.en,
      'es': AppLocale.es,
      'fr': AppLocale.fr,
      'id': AppLocale.id,
      'it': AppLocale.it,
      'ja': AppLocale.ja,
      'ko': AppLocale.ko,
      'pt': AppLocale.pt,
      'ru': AppLocale.ru,
      'tr': AppLocale.tr,
      'zh': AppLocale.zh,
      'zh_Hant': AppLocale.zhHant,
    };
    // What each language calls the cloud: the engine serves RomM too.
    final cloud = RegExp(
      'cloud|nube|nuvem|облак|bulut|クラウド|클라우드|云端|雲端',
      caseSensitive: false,
    );
    final keys = {
      for (final kind in SaveNoticeKind.values) kind.textKey,
      AppLocale.timeToday,
      ...appLocaleEn.keys.where(
        (key) =>
            key.startsWith('save_question_') ||
            key.startsWith('save_not_downloaded') ||
            key.startsWith('save_status_') ||
            key.startsWith('save_notice_'),
      ),
    };

    test('cover every supported language', () {
      expect(languages.keys.toSet(), AppLocale.supportedLanguages.keys.toSet());
      expect(keys, hasLength(30));
    });

    for (final MapEntry(key: code, value: words) in languages.entries) {
      test('in $code are there, are its own, and never say the cloud', () {
        for (final key in keys) {
          final text = words[key];
          expect(text, isA<String>(), reason: key);
          expect((text as String).trim(), isNotEmpty, reason: key);
          expect(text, isNot(matches(cloud)), reason: key);
          final same = text == AppLocale.en[key];
          final mayBeSame = key == AppLocale.saveQuestionServer;
          expect(same && !mayBeSame, code == 'en' && !mayBeSame, reason: key);
        }
      });
    }

    test('of each kind are apart', () {
      expect(
        SaveNoticeKind.values.map(en).toSet(),
        hasLength(SaveNoticeKind.values.length),
      );
    });
  });
}
