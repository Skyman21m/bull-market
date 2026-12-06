import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show Federation, RobosatsNetwork;

import '../network_garage_key.dart';
import '../p2p_failure.dart';
import '../repositories/robot_binding_repository.dart';
import '../repositories/trade_record_repository.dart' show NoteBinding;
import '../repositories/words_note_repository.dart';
import '../robot_binding.dart';
import '../words_note_links.dart';

/// Where a robot of this device stands, read from the feature's database only: the coordinator its index is bound to, with the provenance of that binding, or none, and the history of its key on the robot's network; where the note of the words is kept, what its links read say of the robot (#81, design note § 4); for a robot bound on its network, whether the device holds a trade record of it (#352).
///
/// It is the Garage's local read of a robot, at each display: it sends nothing and writes nothing.
final class ReadRobotStandingUsecase {
  final RobotBindingRepository _bindings;

  /// The links of the note of the words read, where the shell lent the relays; `null` otherwise, and the standing says no link.
  final WordsNoteRepository? _notes;
  final Federation _federation;

  /// `TradeRecordRepository.noteBindingsOf`: every binding of a network with whether its robot has a trade record, open or closed, read only (#352); `null` where the trade records are not given, and the standing says no record.
  final Future<Result<List<NoteBinding>, P2pFailure>> Function(
    RobosatsNetwork network,
  )?
  _records;

  const ReadRobotStandingUsecase(
    this._bindings, {
    this._notes,
    this._federation = Federation.robosats,
    this._records,
  });

  /// The standing of [robot], on the network of the key it was derived from, which [robot] carries with the key's fingerprint and never gives apart.
  ///
  /// The standing holds none of the robot's token, key or fingerprint; its [RobotStanding.noteLinks] is what `WordsNoteLinks.linksOf` decides from the links that name the robot.
  /// A database that cannot be read, the links included, is a [P2pStorageFailure].
  /// For a robot bound on its network, whether the device holds a trade record of it is read after the binding, in a second statement: harmless, a record is never deleted, and one written in between is read at the next display.
  @useResult
  Future<Result<RobotStanding, P2pFailure>> execute(NetworkRobot robot) async {
    final standing = switch (await _bindings.standingOf(robot.slot)) {
      Ok(:final value) => await _withRecord(robot, value),
      final Err<RobotStanding, P2pFailure> failed => failed,
    };
    final notes = _notes;
    if (notes == null) return standing;
    switch (standing) {
      case Ok(:final value):
        return switch (await notes.linksNaming(robot.slot)) {
          Ok(value: final links) => Ok(
            value.withNoteLinks(
              WordsNoteLinks.linksOf(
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

  /// [standing] with whether the device holds a trade record of [robot], for a robot bound on its network (#352): any record, open or closed.
  Future<Result<RobotStanding, P2pFailure>> _withRecord(
    NetworkRobot robot,
    RobotStanding standing,
  ) async {
    final records = _records;
    final binding = standing.binding;
    if (records == null ||
        binding == null ||
        binding.coordinator.network != robot.network) {
      return Ok(standing);
    }
    return switch (await records(robot.network)) {
      Ok(:final value) => Ok(
        standing.withTradeRecord(
          value.any(
            (bound) =>
                bound.robot == robot.slot &&
                (bound.tradeOpen || bound.tradeClosed),
          ),
        ),
      ),
      Err(:final failure) => Err(failure),
    };
  }
}
