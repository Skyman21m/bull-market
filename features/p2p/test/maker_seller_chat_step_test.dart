import 'dart:convert';
import 'dart:math';

import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade/trade_answer.dart';
import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/domain/trade/trade_chat.dart';
import 'package:p2p/src/domain/trade/trade_chat_step.dart';
import 'package:p2p/src/domain/trade/trade_make.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_warning.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/trade/trade_reader.dart';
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

  // The release leaves only for the contract of the status the button was pressed at: the same `TradeTrail.take` and the same trade sats (`tradeSatoshis`, fixed at the take). The request names no contract (`confirm:{order.id}:{short_alias}`), so the read just before it is the only place to tell. The first two tests build the status of the tap over a trail held at 8, without writing it, to drive the use case alone; the others go through the watch, the last ones through what it stores of a coordinator that contradicts itself while the dialog is open (the order back in the book, or at 8, after 10).
  group('« Confirm … received » for the contract the tap was made for (#235)', () {
    /// A sell order made here on the real clock, its maker bond locked from another wallet, taken by robot 5, its escrow locked: at 8, the buyer's invoice awaited, as a read stored it (contract 0, robot 5 its taker).
    Future<(MakeHarness, TradeRecord, TradeSeen)> atEight() async {
      final app = await MakeHarness.start();
      final start = realNow.subtract(const Duration(hours: 12));
      if (start.isAfter(app.now)) app.setClockOnly(start.difference(app.now));
      app.coordinator.playsChatStep = true;
      final record = switch (await app.makeOrder(
        MakeHarness.request(sell: true),
      )) {
        Ok(value: final MakeStarted started) => started.record,
        final other => fail('not made: $other'),
      };
      final id = record.orderId;
      await readAgain(app, record);
      app.coordinator
        ..lockMakerBond(id)
        ..take(id, app.robot(5));
      await readAgain(app, record);
      app.coordinator.lockEscrow(id);
      final eight = await readAgain(app, record);
      expect(eight.status.position, TradePosition.waitingForPayout);
      expect(eight.status.trail.take, 0);
      return (app, record, eight);
    }

    /// While the app does not read, the order goes back to the book, robot 4 takes it, the maker locks the new escrow from another client with the same Garage Key, the buyer gives its invoice and says the fiat sent: 10, a next contract.
    void takenAgainToTen(MakeHarness app, int id) => app.coordinator
      ..backToBook(id)
      ..take(id, app.robot(4))
      ..lockEscrow(id)
      ..buyerGivesInvoice(id)
      ..buyerSentFiat(id);

    /// The status a read of [record]'s order now gives over the trail on disk, as the screen would show it, marked stored but never written: the trail on disk stays where it is.
    Future<TradeSeen> shownNotWritten(
      MakeHarness app,
      TradeRecord record,
    ) async {
      final open = switch (await app.reader.open(record)) {
        TradeOpened(:final trade) => trade,
        final other => fail('not opened: $other'),
      };
      final requests = app.limiter.open(open.robot.identity.sessionKey);
      final read = await app.reader.readOrder(
        requests,
        record,
        open.robot,
        open.coordinator,
        times: app.reader.request(),
      );
      requests.close();
      final order = switch (read) {
        Ok(value: Ok(:final value)) => value,
        final other => fail('not read: $other'),
      };
      final status = TradeStatus.from(
        previous: open.seen.status,
        answer: TradeOrderRead(order),
        terms: open.terms,
        now: app.now,
        reader: Bolt11Reader(app.coordinator.decoder),
      );
      return TradeSeen(status, order: order, stored: true);
    }

    test(
      'the status the tap was made for is 10 of contract 0; the order read again is 10 of the next contract, seen late: nothing sent, the status read again shown with the refusal; a tap on it confirms once',
      () async {
        final (app, record, _) = await atEight();
        final id = record.orderId;
        // The status the button was pressed at: 10 of the contract kept (robot 5's), never written, so that the trail on disk stays at 8.
        app.coordinator
          ..buyerGivesInvoice(id)
          ..buyerSentFiat(id);
        final tapped = await shownNotWritten(app, record);
        expect(ChatStepAction.confirmFiatReceived.offeredAt(tapped), isTrue);
        expect(tapped.status.trail.take, 0);
        expect(tapped.status.trail.takerHashId, app.robot(5).hashId.hex);
        // Then the order is taken again and brought to 10 while the app does not read.
        takenAgainToTen(app, id);
        final result = await app.chat.confirmFiatReceived(record, tapped);
        final moved = switch (result) {
          Err(failure: final ChatStepStatusMoved moved) => moved,
          Ok(:final value) => fail('sent: $value'),
          Err(:final failure) => fail('not refused as moved: $failure'),
        };
        expect(app.coordinator.sellerConfirmations, 0);
        expect(sent(app, ScriptedMakerRequest.confirm), 0);
        expect(app.coordinator.order(id).status, 10);
        // What the screen shows with the refusal: the contract read again, seen late, which offers « Confirm … received » to a new tap.
        expect(moved.seen.stored, isTrue);
        expect(moved.seen.status.trail.take, 1);
        expect(moved.seen.status.trail.takerHashId, app.robot(4).hashId.hex);
        expect(moved.seen.status.has<ContractSeenLate>(), isTrue);
        expect(moved.record, isNotNull);
        // Another `take`: an order that moved on, not terms that changed (decided on 2026-12-10).
        expect(moved.termsChanged, isFalse);
        expect(
          ChatStepAction.confirmFiatReceived.offeredAt(moved.seen),
          isTrue,
        );
        // A tap on the contract shown: confirmed once.
        final again = switch (await app.chat.confirmFiatReceived(
          moved.record ?? record,
          moved.seen,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(again, isA<ChatStepDone>());
        expect(again.seen.status, isA<SendingSats>());
        expect(app.coordinator.sellerConfirmations, 1);
        expect(app.coordinator.order(id).status, 13);
      },
    );

    test(
      'the status the tap was made for is already the next contract, seen late, the trail on disk still at 8: the read again of that contract confirms once; the contract compared is the tap\'s, not the one on disk',
      () async {
        final (app, record, _) = await atEight();
        final id = record.orderId;
        takenAgainToTen(app, id);
        final tapped = await shownNotWritten(app, record);
        expect(tapped.status.trail.take, 1);
        expect(ChatStepAction.confirmFiatReceived.offeredAt(tapped), isTrue);
        final stored = await app.trailOf(record);
        expect(stored?.take, 0);
        final outcome = switch (await app.chat.confirmFiatReceived(
          record,
          tapped,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(outcome, isA<ChatStepDone>());
        expect(app.coordinator.sellerConfirmations, 1);
        expect(app.coordinator.order(id).status, 13);
      },
    );

    test(
      'a contract seen late and shown at 10, read again unchanged: confirmed in one tap',
      () async {
        final (app, record, _) = await atEight();
        takenAgainToTen(app, record.orderId);
        final ten = await readAgain(app, record);
        expect(ten.status.trail.take, 1);
        expect(ten.status.has<ContractSeenLate>(), isTrue);
        expect(ChatStepAction.confirmFiatReceived.offeredAt(ten), isTrue);
        final outcome = switch (await app.chat.confirmFiatReceived(
          record,
          ten,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(outcome, isA<ChatStepDone>());
        expect(outcome.seen.status, isA<SendingSats>());
        expect(app.coordinator.sellerConfirmations, 1);
        expect(app.coordinator.order(record.orderId).status, 13);
      },
    );

    test(
      'two taps close together on the same status: one confirmation sent, the second done with nothing sent',
      () async {
        final (app, record, ten, _) = await atNine(
          move: (app, id) => app.coordinator.buyerSentFiat(id),
        );
        final outcomes = await Future.wait([
          app.chat.confirmFiatReceived(record, ten),
          app.chat.confirmFiatReceived(record, ten),
        ]);
        expect(app.coordinator.sellerConfirmations, 1);
        expect(sent(app, ScriptedMakerRequest.confirm), 1);
        for (final outcome in outcomes) {
          expect(
            outcome,
            isA<Ok<ChatStepOutcome, ChatStepRefusal>>().having(
              (ok) => ok.value,
              'outcome',
              isA<ChatStepDone>(),
            ),
          );
        }
        expect(app.coordinator.order(record.orderId).status, 13);
      },
    );

    /// A refused release: nothing sent, the read again shown with the refusal, stored, offering « Confirm … received » to a new tap, which confirms it once.
    Future<ChatStepStatusMoved> refusedThenConfirmed(
      MakeHarness app,
      TradeRecord record,
      TradeSeen tapped,
    ) async {
      final moved = switch (await app.chat.confirmFiatReceived(
        record,
        tapped,
      )) {
        Err(failure: final ChatStepStatusMoved moved) => moved,
        Ok(:final value) => fail('sent: $value'),
        Err(:final failure) => fail('not refused as moved: $failure'),
      };
      expect(app.coordinator.sellerConfirmations, 0);
      expect(sent(app, ScriptedMakerRequest.confirm), 0);
      expect(moved.seen.stored, isTrue);
      expect(ChatStepAction.confirmFiatReceived.offeredAt(moved.seen), isTrue);
      final again = switch (await app.chat.confirmFiatReceived(
        moved.record ?? record,
        moved.seen,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(again, isA<ChatStepDone>());
      expect(app.coordinator.sellerConfirmations, 1);
      expect(app.coordinator.order(record.orderId).status, 13);
      return moved;
    }

    /// 10 stored by the watch (contract 0, robot 5), the status of the tap; then a read of the order back in the book, which the watch stores (a coordinator that says so after the chat: `TradeStatusUnexpected`, not refused); then [retaker] takes it and brings it to 10 while the app does not read.
    Future<(MakeHarness, TradeRecord, TradeSeen)> backInBookThenTen(
      int retaker,
    ) async {
      final (app, record, ten, _) = await atNine(
        move: (app, id) => app.coordinator.buyerSentFiat(id),
      );
      final id = record.orderId;
      expect(ChatStepAction.confirmFiatReceived.offeredAt(ten), isTrue);
      expect(ten.status.trail.take, 0);
      app.coordinator.backToBook(id);
      final book = await readAgain(app, record);
      expect(book.status.position, TradePosition.public);
      expect(book.status.trail.take, 0);
      expect(book.status.has<TradeStatusUnexpected>(), isTrue);
      app.coordinator
        ..take(id, app.robot(retaker))
        ..lockEscrow(id)
        ..buyerGivesInvoice(id)
        ..buyerSentFiat(id);
      return (app, record, ten);
    }

    test(
      'reached through the watch: 10 stored, then the order read back in the book and stored, then robot 4 brings it to 10: the next contract, seen late, is refused, then confirmed by a new tap',
      () async {
        final (app, record, ten) = await backInBookThenTen(4);
        final moved = await refusedThenConfirmed(app, record, ten);
        expect(moved.seen.status.trail.take, 1);
        expect(moved.seen.status.trail.takerHashId, app.robot(4).hashId.hex);
        expect(moved.termsChanged, isFalse);
      },
    );

    test(
      'the same through the watch with robot 5, the taker of the contract tapped, taking the order again: another contract all the same, refused, then confirmed by a new tap',
      () async {
        final (app, record, ten) = await backInBookThenTen(5);
        final moved = await refusedThenConfirmed(app, record, ten);
        expect(moved.seen.status.trail.take, 1);
        expect(moved.seen.status.trail.takerHashId, app.robot(5).hashId.hex);
        // Another `take`, the same sats (robot 5 takes the fixed order again): an order that moved on.
        expect(moved.termsChanged, isFalse);
      },
    );

    for (final again in const [150.0, 50.0]) {
      test(
        'the same take, another contract: a range, 10 stored at 100 (robot 5), the order read at 8 and stored, then robot 5 takes it again for $again and brings it to 10: other trade sats (${again > 100 ? 'more' : 'fewer'}), refused, then confirmed by a new tap',
        () async {
          final app = await MakeHarness.start();
          final start = realNow.subtract(const Duration(hours: 12));
          if (start.isAfter(app.now)) {
            app.setClockOnly(start.difference(app.now));
          }
          app.coordinator.playsChatStep = true;
          final record = switch (await app.makeOrder(
            MakeHarness.request(sell: true, range: (50, 150)),
          )) {
            Ok(value: final MakeStarted started) => started.record,
            final other => fail('not made: $other'),
          };
          final id = record.orderId;
          await readAgain(app, record);
          app.coordinator
            ..lockMakerBond(id)
            ..take(id, app.robot(5), amount: 100);
          await readAgain(app, record);
          app.coordinator
            ..lockEscrow(id)
            ..buyerGivesInvoice(id)
            ..peerPublicKey = keyOf(app.robot(5), 235).key.publicKey.armored
            ..buyerSentFiat(id);
          final ten = await readAgain(app, record);
          expect(ChatStepAction.confirmFiatReceived.offeredAt(ten), isTrue);
          expect((ten.status as Chatting).amount.value, 100);
          final tappedSats = ten.order?.tradeSatoshis;
          expect(tappedSats, isNotNull);
          // A coordinator that shows 8 after the chat: stored, with `TradeStatusUnexpected`.
          app.coordinator.order(id)
            ..status = 8
            ..fiatSent = false;
          final eight = await readAgain(app, record);
          expect(eight.status.position, TradePosition.waitingForPayout);
          expect(eight.status.trail.take, 0);
          await app.elapse(const Duration(minutes: 5));
          app.coordinator
            ..backToBook(id)
            ..take(id, app.robot(5), amount: again)
            ..lockEscrow(id)
            ..buyerGivesInvoice(id)
            ..buyerSentFiat(id);
          final moved = await refusedThenConfirmed(app, record, ten);
          // Not told apart by the trail: the same take, the amount kept the one before.
          expect(moved.seen.status.trail.take, 0);
          expect(moved.seen.order?.tradeSatoshis, isNot(tappedSats));
          // The same `take` with other sats: the order's terms changed (decided on 2026-12-10, #235).
          expect(moved.termsChanged, isTrue);
        },
      );
    }

    test(
      'another take with other sats: a range, 10 stored at 100 (robot 5), the order read back in the book and stored, then robot 5 takes it again for 150 and brings it to 10: a next contract seen late with other trade sats, said as an order that moved on, never as terms that changed; then confirmed by a new tap',
      () async {
        final app = await MakeHarness.start();
        final start = realNow.subtract(const Duration(hours: 12));
        if (start.isAfter(app.now)) {
          app.setClockOnly(start.difference(app.now));
        }
        app.coordinator.playsChatStep = true;
        final record = switch (await app.makeOrder(
          MakeHarness.request(sell: true, range: (50, 150)),
        )) {
          Ok(value: final MakeStarted started) => started.record,
          final other => fail('not made: $other'),
        };
        final id = record.orderId;
        await readAgain(app, record);
        app.coordinator
          ..lockMakerBond(id)
          ..take(id, app.robot(5), amount: 100);
        await readAgain(app, record);
        app.coordinator
          ..lockEscrow(id)
          ..buyerGivesInvoice(id)
          ..peerPublicKey = keyOf(app.robot(5), 235).key.publicKey.armored
          ..buyerSentFiat(id);
        final ten = await readAgain(app, record);
        expect(ChatStepAction.confirmFiatReceived.offeredAt(ten), isTrue);
        expect(ten.status.trail.take, 0);
        final tappedSats = ten.order?.tradeSatoshis;
        expect(tappedSats, isNotNull);
        app.coordinator.backToBook(id);
        final book = await readAgain(app, record);
        expect(book.status.position, TradePosition.public);
        await app.elapse(const Duration(minutes: 5));
        app.coordinator
          ..take(id, app.robot(5), amount: 150)
          ..lockEscrow(id)
          ..buyerGivesInvoice(id)
          ..buyerSentFiat(id);
        final moved = await refusedThenConfirmed(app, record, ten);
        // Both differ: another `take` and other sats. The `take` is compared first, so the refusal is an order that moved on.
        expect(moved.seen.status.trail.take, 1);
        expect(moved.seen.order?.tradeSatoshis, isNot(tappedSats));
        expect(moved.termsChanged, isFalse);
      },
    );
  });
}
