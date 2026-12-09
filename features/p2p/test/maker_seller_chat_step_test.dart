import 'dart:convert';
import 'dart:math';

import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/domain/trade/trade_chat.dart';
import 'package:p2p/src/domain/trade/trade_chat_step.dart';
import 'package:p2p/src/domain/trade/trade_make.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/testing.dart' show ScriptedMakerRequest;
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/key_output.dart';
import 'support/make_harness.dart';

/// The chat step of a sell order made here (#235, follow-ups of the reviews of #232, #188): the chat's messages and its export, « Open Dispute », the collaborative cancel and the refusal 1028 of « Confirm … received », for a maker seller, over the real records, reader and use cases, the coordinator played by `ScriptedMakerCoordinator` with its chat step on (`playsChatStep`): never a real coordinator, key, token or message, nothing paid.
void main() {
  // The real clock: the robots' keys are dated by it, a day back, and the coordinator checks the signatures by it.
  final realNow = DateTime.now().toUtc();

  /// The key the official client would make for [identity], the buyer who takes the order.
  UnlockedRobotPgpKey keyOf(RobotIdentity identity, int seed) {
    final key = switch (RobotPgpKey.generateWith(
      identity,
      now: realNow,
      random: Random(seed),
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    return switch (key.unlock(identity)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
  }

  int sent(MakeHarness app, ScriptedMakerRequest kind) =>
      app.coordinator.received.where((k) => k == kind).length;

  /// The status [record] shows at a read of the watch, stored.
  Future<TradeSeen> readAgain(MakeHarness app, TradeRecord record) async {
    final run = app.watchOf(record);
    await app.elapse(const Duration(seconds: 10));
    final last = run.lastStatus;
    await run.subscription.cancel();
    expect(last.stored, isTrue);
    return last.seen;
  }

  /// A sell order made here on the real clock, its maker bond locked from another wallet, taken by robot 5, its escrow locked and the buyer's invoice given: at 9, the chat, as a read stored it; the buyer's key given by the chat unless not [peerKey]; then [move]d by the coordinator and read again.
  Future<(MakeHarness, TradeRecord, TradeSeen, UnlockedRobotPgpKey)> atNine({
    bool peerKey = true,
    void Function(MakeHarness app, int orderId)? move,
  }) async {
    final app = await MakeHarness.start();
    // Within the day the robots' keys are back-dated by (`RobotPgpKey.generate`), and never after the real clock, which checks every signature: half a day back, so that the chat's messages and the signed actions both hold, the dispute's six hours included.
    final start = realNow.subtract(const Duration(hours: 12));
    if (start.isAfter(app.now)) app.setClockOnly(start.difference(app.now));
    app.coordinator.playsChatStep = true;
    final record = switch (await app.makeOrder(
      MakeHarness.request(sell: true),
    )) {
      Ok(value: final MakeStarted started) => started.record,
      final other => fail('not made: $other'),
    };
    expect(record.role, TradeRole.seller);
    final id = record.orderId;
    // The maker's first read at 0 makes the bond, which another wallet pays.
    await readAgain(app, record);
    app.coordinator
      ..lockMakerBond(id)
      ..take(id, app.robot(5));
    // The read at 6 makes the escrow, which another wallet pays.
    await readAgain(app, record);
    app.coordinator
      ..lockEscrow(id)
      ..buyerGivesInvoice(id);
    final buyer = keyOf(app.robot(5), 235);
    if (peerKey) {
      app.coordinator.peerPublicKey = buyer.key.publicKey.armored;
    }
    move?.call(app, id);
    final seen = await readAgain(app, record);
    expect(seen.status, isA<Chatting>());
    return (app, record, seen, buyer);
  }

  /// The robot that made the order, the maker.
  RobotIdentity makerOf(MakeHarness app, TradeRecord record) =>
      app.coordinator.order(record.orderId).maker;

  PgpPublicKey ourKey(MakeHarness app, TradeRecord record) =>
      switch (PgpPublicKey.parse(
        app.coordinator.publicKeyOf(makerOf(app, record)) ?? '',
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// [text] written by the buyer [from] to this robot, as the official client posts it.
  OutgoingChatMessage written(
    MakeHarness app,
    TradeRecord record,
    UnlockedRobotPgpKey from,
    String text,
  ) => switch (from.encryptChatMessageToPost(
    text,
    peer: ourKey(app, record),
    now: app.now,
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  Future<ChatView> read(
    MakeHarness app,
    TradeRecord record,
    TradeSeen seen,
  ) async => switch (await app.chatRead.read(record, seen)) {
    Ok(:final value) => value,
    Err(:final failure) => fail('read failed: $failure'),
  };

  group('the chat', () {
    test(
      'the buyer\'s message read with the buyer\'s key pinned, decrypted and signed; this robot\'s message posted once to the coordinator, read back as its own',
      () async {
        final (app, record, seen, buyer) = await atNine();
        final taker = app.robot(5);
        app.coordinator.takerSays(
          record.orderId,
          written(app, record, buyer, 'Hello, seller'),
        );
        final first = await read(app, record, seen);
        expect(first.peerKey, isA<ChatPeerKeyPinned>());
        expect(first.canSend, isTrue);
        final hello = first.entries.single;
        expect(hello.author, ChatAuthor.peer);
        expect(hello.text, 'Hello, seller');
        expect(hello.validSignature, isTrue);
        expect(hello.nick, taker.nickname);
        expect(first.ownKey, ourKey(app, record));
        expect(app.keyring.keepsKeyOf(record.robot), isFalse);

        final posted = await app.chatSend.send(record, seen, 'Sent, thanks');
        expect(posted, isA<Ok<ChatSent, ChatSendRefusal>>());
        expect(sent(app, ScriptedMakerRequest.chatPost), 1);
        final stored = app.coordinator.chat.last;
        expect(stored['nick'], makerOf(app, record).nickname);
        expect(
          '${stored['message']}',
          startsWith('-----BEGIN PGP MESSAGE-----'),
        );
        expect('${stored['message']}', isNot(contains('Sent, thanks')));
        final after = await read(app, record, seen);
        expect(after.entries, hasLength(2));
        final own = after.entries.last;
        expect(own.author, ChatAuthor.self);
        expect(own.text, 'Sent, thanks');
        expect(own.validSignature, isTrue);
      },
    );

    test(
      'the export: this robot\'s key and the buyer\'s, the robot\'s token as the passphrase, every message; the lease closed, nothing printed',
      () async {
        final (app, record, seen, buyer) = await atNine();
        final maker = makerOf(app, record);
        app.coordinator.takerSays(
          record.orderId,
          written(app, record, buyer, 'Hello'),
        );
        await read(app, record, seen);
        final output = await captureKeyOutput(() async {
          final exported = switch (await app.chatExport.execute(record)) {
            Ok(:final value) => value,
            Err(:final failure) => fail('$failure'),
          };
          final credentials = exported['credentials']! as Map<String, Object?>;
          expect(credentials['own_public_key'], ourKey(app, record).armored);
          expect(credentials['peer_public_key'], buyer.key.publicKey.armored);
          expect(credentials['passphrase'], maker.token.reveal());
          expect(
            '${credentials['encrypted_private_key']}',
            startsWith('-----BEGIN PGP PRIVATE KEY BLOCK-----'),
          );
          final messages = exported['messages']! as List<Object?>;
          final hello = messages.single! as Map<String, Object?>;
          expect(hello['plainTextMessage'], 'Hello');
          expect(hello['validSignature'], isTrue);
          expect(hello['userNick'], app.robot(5).nickname);
        });
        expect(output.contains(maker.token.reveal()), isFalse);
        expect(output.contains('Hello'), isFalse);
        expect(app.keyring.keepsKeyOf(record.robot), isFalse);
      },
    );
  });

  group('« Open Dispute »', () {
    test(
      'before its time: refused with what is left, nothing sent; its time come: sent once after a fresh read, 11 shown',
      () async {
        final (app, record, nine, _) = await atNine();
        expect(ChatStepAction.dispute.offeredAt(nine), isTrue);
        app.coordinator.requests.clear();
        expect(
          await app.chat.startDispute(record, nine),
          isA<Err<ChatStepOutcome, ChatStepRefusal>>().having(
            (err) => err.failure,
            'refusal',
            // From the status shown, before any read: no read to show.
            isA<ChatStepTooEarly>().having((t) => t.seen, 'seen', isNull),
          ),
        );
        expect(app.coordinator.requests, isEmpty);
        // The chat's 24 hours: open from the last 18.
        app.setClockOnly(const Duration(hours: 6, minutes: 1));
        final later = await readAgain(app, record);
        final outcome = switch (await app.chat.startDispute(record, later)) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(outcome, isA<ChatStepDone>());
        expect(outcome.seen.status, isA<InDispute>());
        expect(outcome.seen.stored, isTrue);
        expect(sent(app, ScriptedMakerRequest.dispute), 1);
        expect(app.coordinator.order(record.orderId).status, 11);
      },
    );
  });

  group('the collaborative cancel', () {
    CancelOutcome outcomeOf(Result<CancelOutcome, CancelRefusal> result) =>
        switch (result) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };

    test(
      'asked first by this robot: sent once, guarded with 9, the ask shown; accepted by the buyer, the next read shows it cancelled',
      () async {
        final (app, record, seen, _) = await atNine();
        expect((seen.status as Chatting).askedToCancel, isFalse);
        final outcome = outcomeOf(await app.cancel.execute(record, seen));
        expect(outcome, isA<CancelDone>());
        expect(
          outcome.seen.status,
          isA<Chatting>().having((c) => c.askedToCancel, 'asked', isTrue),
        );
        expect(sent(app, ScriptedMakerRequest.cancel), 1);
        final ask = app.coordinator.requests.lastWhere(
          (r) =>
              r.url.path == '/api/order/' &&
              r.method == CoordinatorHttpMethod.post,
        );
        final body = jsonDecode(utf8.decode(ask.body ?? const [])) as Object?;
        expect(
          body,
          isA<Map<String, Object?>>()
              .having((b) => b['action'], 'action', 'cancel')
              .having((b) => b['cancel_status'], 'guard', 9),
        );
        final made = app.coordinator.order(record.orderId);
        expect(made.makerAskedCancel, isTrue);
        expect(made.status, 9);
        app.coordinator.takerAsksToCancel(record.orderId);
        expect(made.status, 12);
        final run = app.watchOf(outcome.record);
        await app.elapse(const Duration(seconds: 15));
        expect(run.lastStatus.seen.status, isA<Cancelled>());
        await run.subscription.cancel();
      },
    );

    test(
      'asked first by the buyer: shown, and this robot\'s ask cancels for both',
      () async {
        final (app, record, seen, _) = await atNine(
          move: (app, id) => app.coordinator.takerAsksToCancel(id),
        );
        expect((seen.status as Chatting).peerAskedToCancel, isTrue);
        final outcome = outcomeOf(await app.cancel.execute(record, seen));
        expect(outcome, isA<CancelDone>());
        expect(outcome.seen.status, isA<Cancelled>());
        expect(app.coordinator.order(record.orderId).status, 12);
        expect(sent(app, ScriptedMakerRequest.cancel), 1);
      },
    );

    test(
      'an ask that lands after the buyer\'s « fiat sent »: refused by the guard, nothing cancelled, the trade moved on',
      () async {
        final (app, record, seen, _) = await atNine();
        app.coordinator.buyerSentFiat(record.orderId);
        final outcome = outcomeOf(await app.cancel.execute(record, seen));
        expect(
          outcome,
          isA<CancelNotDone>().having(
            (n) => n.cause,
            'cause',
            isA<OrderStatusChanged>(),
          ),
        );
        expect(
          outcome.seen.status,
          isA<Chatting>().having((c) => c.fiatSent, 'fiat sent', isTrue),
        );
        final made = app.coordinator.order(record.orderId);
        expect(made.status, 10);
        expect(made.makerAskedCancel, isFalse);
      },
    );
  });

  group('« Confirm … received »', () {
    test(
      'refused with 1028 (the escrow not above the payout): not done, its cause the coordinator\'s refusal (`EscrowBelowPayout`), nothing settled',
      () async {
        final (app, record, ten, _) = await atNine(
          move: (app, id) => app.coordinator.buyerSentFiat(id),
        );
        expect(ChatStepAction.confirmFiatReceived.offeredAt(ten), isTrue);
        app.coordinator.escrowBelowPayout = true;
        final outcome = switch (await app.chat.confirmFiatReceived(
          record,
          ten,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(
          outcome,
          isA<ChatStepNotDone>().having(
            (o) => o.cause,
            'cause',
            isA<EscrowBelowPayout>(),
          ),
        );
        expect(app.coordinator.sellerConfirmations, 1);
        final made = app.coordinator.order(record.orderId);
        expect(made.status, 10);
        expect(made.bondReturned, isFalse);
      },
    );
  });
}
