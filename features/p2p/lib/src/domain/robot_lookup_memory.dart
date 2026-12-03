import 'robot_binding.dart';
import 'usecases/read_robot_at_named_coordinators_usecase.dart'
    show RobotNamedAnswer;

/// What the lookups of robots on every coordinator found in this run of the app (#360, step 8 of the design note, decided on 2026-12-03): for each robot, by its slot, the answer of each coordinator that told something a second request would not change (it knows the robot, does not know it, or answered with another robot or a pair its token does not prove: [RobotNamedAnswer.settled]).
///
/// In memory only, one object for the feature, which the locator creates: nothing of a lookup is written to the database but the binding of a robot one coordinator alone knows, and a restart forgets the rest, as the official client presents its robots again at each start.
/// So a robot shown again in the same run is asked only of the coordinators without such an answer (none once every one answered), and « Retry » only of those.
/// The lookup use case writes an answer as it comes, the panel of the robot closed or not.
/// It holds no token and no key: robot slots, aliases, and what each coordinator said of the robot's orders.
final class RobotLookupMemory {
  final Map<RobotSlot, Map<String, RobotNamedAnswer>> _answers = {};

  /// The settled answers kept for [robot], by the coordinator's short alias.
  Map<String, RobotNamedAnswer> answersOf(RobotSlot robot) =>
      Map.unmodifiable(_answers[robot] ?? const <String, RobotNamedAnswer>{});

  /// Keeps [answer] for [robot] when it is settled; an answer that is not (a failure, a refusal) is not kept, so that the next display asks that coordinator again.
  void keep(RobotSlot robot, RobotNamedAnswer answer) {
    if (!answer.settled) return;
    (_answers[robot] ??= {})[answer.coordinator.shortAlias] = answer;
  }
}
