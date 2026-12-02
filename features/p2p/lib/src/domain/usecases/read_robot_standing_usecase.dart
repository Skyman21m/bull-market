import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show Federation;

import '../network_garage_key.dart';
import '../p2p_failure.dart';
import '../repositories/robot_binding_repository.dart';
import '../repositories/words_note_repository.dart';
import '../robot_binding.dart';
import '../words_note_bindings.dart';

/// Where a robot of this device stands, read from the feature's database only: the coordinator its index is bound to, with the provenance of that binding, or none, and the history of its key on the robot's network; where the note of the words is kept, what its links read say of the robot (#81, design note § 4).
///
/// It is the Garage's local read of a robot, at each display: it sends nothing and writes nothing.
final class ReadRobotStandingUsecase {
  final RobotBindingRepository _bindings;

  /// The links of the note of the words read, where the shell lent the relays; `null` otherwise, and the standing says no link.
  final WordsNoteRepository? _notes;
  final Federation _federation;

  const ReadRobotStandingUsecase(
    this._bindings, {
    WordsNoteRepository? notes,
    Federation federation = Federation.robosats,
  }) : _notes = notes,
       _federation = federation;

  /// The standing of [robot], on the network of the key it was derived from, which [robot] carries with the key's fingerprint and never gives apart.
  ///
  /// The standing holds none of the robot's token, key or fingerprint; its [RobotStanding.noteLinks] is what `WordsNoteBindings.linksOf` decides from the links that name the robot.
  /// A database that cannot be read, the links included, is a [P2pStorageFailure].
  @useResult
  Future<Result<RobotStanding, P2pFailure>> execute(NetworkRobot robot) async {
    final standing = await _bindings.standingOf(robot.slot);
    final notes = _notes;
    if (notes == null) return standing;
    switch (standing) {
      case Ok(:final value):
        return switch (await notes.linksNaming(robot.slot)) {
          Ok(value: final links) => Ok(
            value.withNoteLinks(
              WordsNoteBindings.linksOf(
                links,
                bound: value.binding?.coordinator,
                network: robot.network,
                federation: _federation,
              ),
            ),
          ),
          Err(:final failure) => Err(failure),
        };
      case Err():
        return standing;
    }
  }
}
