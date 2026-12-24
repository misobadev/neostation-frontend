import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/retro_achievements_user.dart';

RetroAchievementsUser _user(Map<String, dynamic> points) =>
    RetroAchievementsUser.fromJson({'User': 'Player', ...points});

void main() {
  group('RetroAchievementsUser.displayPoints', () {
    test('a casual-only player shows their casual points, not 0', () {
      final user = _user({'TotalPoints': 0, 'TotalSoftcorePoints': 1250});
      expect(user.isCasual, isTrue);
      expect(user.displayPoints, 1250);
    });

    test('a hardcore player shows their hardcore points', () {
      final user = _user({'TotalPoints': 900, 'TotalSoftcorePoints': 40});
      expect(user.isCasual, isFalse);
      expect(user.displayPoints, 900);
    });

    test('points sent as strings still parse', () {
      final user = _user({'TotalPoints': '0', 'TotalSoftcorePoints': '75'});
      expect(user.displayPoints, 75);
    });

    test('a new account with no points shows 0', () {
      final user = _user({'TotalPoints': null});
      expect(user.displayPoints, 0);
    });
  });
}
