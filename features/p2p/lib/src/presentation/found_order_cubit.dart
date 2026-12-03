import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:meta/meta.dart';

import '../domain/found_order.dart';
import '../domain/robot_binding.dart';
import '../domain/robot_request_limiter.dart';
import '../domain/usecases/trade/recover_trade_usecase.dart';

/// [RecoverTradeUsecase.read], which the locator gives the cubit.
typedef FoundOrderReader =
    Future<FoundOrderRead> Function(
      RobotSlot robot,
      int orderId, {
      required RobotCallOwner owner,
      required bool Function() stillShown,
    });

/// [RecoverTradeUsecase.release], which the locator gives the cubit.
typedef FoundOrderRelease =
    Future<void> Function(RobotSlot robot, {required RobotCallOwner owner});

/// What the sheet of a found order shows (#354).
@immutable
sealed class FoundOrderState {
  const FoundOrderState();
}

/// The order is being read at the robot's coordinator.
final class FoundOrderReading extends FoundOrderState {
  const FoundOrderReading();
}

/// What the last read gave.
final class FoundOrderReadDone extends FoundOrderState {
  final FoundOrderRead read;

  const FoundOrderReadDone(this.read);

  /// Whether « Retry » reads the order again: after a read that did not show it, never once it is shown.
  bool get mayRetry => switch (read) {
    FoundOrderShown() ||
    FoundOrderNotParticipant() ||
    FoundOrderTakenOver() => false,
    FoundOrderRefused() || FoundOrderNotRead() => true,
  };
}

/// The read-only sheet of the order of a robot found again (#354): one read when the sheet opens and one on « Retry », nothing else.
///
/// It offers no action: no payment, no cancel, no confirmation, no message, no way to the trade screen. Closing it lets go of the robot's calls of this sheet ([FoundOrderRelease]), as the Garage's panel does.
class FoundOrderCubit extends Cubit<FoundOrderState> {
  final RobotSlot _robot;
  final int _orderId;
  final FoundOrderReader _read;
  final FoundOrderRelease _release;

  /// The owner of this sheet's calls: its release stops them, never a call of a trade of the robot.
  final RobotCallOwner _calls = RobotCallOwner();

  bool _reading = false;

  FoundOrderCubit(this._robot, this._orderId, this._read, this._release)
    : super(const FoundOrderReading());

  /// The read of the opening; a second call does nothing.
  Future<void> start() async {
    if (isClosed || _reading || state is FoundOrderReadDone) return;
    await _readOnce();
  }

  /// « Retry », after a read that did not show the order: one read more.
  Future<void> retry() async {
    final current = state;
    if (isClosed || _reading) return;
    if (current is! FoundOrderReadDone || !current.mayRetry) return;
    emit(const FoundOrderReading());
    await _readOnce();
  }

  Future<void> _readOnce() async {
    _reading = true;
    try {
      // The order is recorded only while this sheet is open when the answer comes (functional review of PR 356, R3).
      final read = await _read(
        _robot,
        _orderId,
        owner: _calls,
        stillShown: () => !isClosed,
      );
      if (!isClosed) emit(FoundOrderReadDone(read));
    } finally {
      _reading = false;
    }
  }

  @override
  Future<void> close() async {
    await super.close();
    // Closed first, so that an answer arriving during the release is ignored.
    await _release(_robot, owner: _calls);
  }
}
