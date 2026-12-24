import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghillie/main.dart';
import 'package:ghillie/screens/subscriptions_screen.dart';
import 'package:ghillie/wallet/amount.dart';
import 'package:ghillie/wallet/demo_wallet.dart';
import 'package:ghillie/wallet/reminders.dart';
import 'package:ghillie/wallet/subscriptions.dart';
import 'package:ghillie/wallet/wallet_service.dart';

const miner = 'QRDxe3VEFdw3pgkqkDJwy8BCzRJxf49EwC7xCPBGchvF55si1tj45rreWb1bU1MoZp9iWaKHHQHV4gHutjkxuQrR1PN3Lxcb9';

class _SlowWallet extends DemoWallet {
  final sent = Completer<String>();
  @override
  Future<String> commitSend(SendDraft draft) => sent.future;
}

void main() {
  Subscription sub({int day = 10, String? paid}) =>
      Subscription(id: 'a', name: 'VPN', address: miner, amount: CamoAmount.tryParse('10')!, day: day, paidMonth: paid);

  test('due on its day and after, until paid that month', () {
    expect(sub().isDue(DateTime(2027, 1, 9)), isFalse);
    expect(sub().isDue(DateTime(2027, 1, 10)), isTrue);
    expect(sub().isDue(DateTime(2027, 1, 25)), isTrue);
    expect(sub(paid: '2027-01').isDue(DateTime(2027, 1, 25)), isFalse);
    expect(sub(paid: '2027-01').isDue(DateTime(2027, 2, 10)), isTrue);
    expect(sub().nextDate(DateTime(2027, 1, 9)), DateTime(2027, 1, 10));
    expect(sub(paid: '2027-01').nextDate(DateTime(2027, 1, 12)), DateTime(2027, 2, 10));
    expect(sub(paid: '2027-12').nextDate(DateTime(2027, 12, 20)), DateTime(2028, 1, 10));
  });

  test('day 29-31 falls on the last day of shorter months', () {
    expect(sub(day: 31).isDue(DateTime(2027, 2, 27)), isFalse);
    expect(sub(day: 31).isDue(DateTime(2027, 2, 28)), isTrue);
    expect(sub(day: 31).isDue(DateTime(2027, 4, 30)), isTrue);
    expect(sub(day: 31).nextDate(DateTime(2027, 1, 31)), DateTime(2027, 1, 31));
    expect(sub(day: 31, paid: '2027-01').nextDate(DateTime(2027, 1, 31)), DateTime(2027, 2, 28));
    expect(sub(day: 30, paid: '2028-01').nextDate(DateTime(2028, 1, 31)), DateTime(2028, 2, 29));
  });

  test('a first date in the future: not due before it, then monthly', () {
    final s = Subscription(
        id: 'b', name: 'Host', address: miner, amount: CamoAmount.tryParse('3')!, day: 5, start: DateTime(2027, 3, 5));
    expect(s.isDue(DateTime(2027, 2, 20)), isFalse); // day 5 has passed in Feb, but it starts in March
    expect(s.nextDate(DateTime(2027, 2, 20)), DateTime(2027, 3, 5));
    expect(s.isDue(DateTime(2027, 3, 5)), isTrue);
    final again = Subscription.fromJson(s.toJson())!;
    expect(again.start, DateTime(2027, 3, 5));
    expect(again.isDue(DateTime(2027, 3, 4)), isFalse);
  });

  test('reminders: 9:00 on the next due day, skipped once passed, never names the payment', () async {
    final now = DateTime(2027, 1, 9, 12);
    expect(plan([sub(day: 10)], now).single.$2, DateTime(2027, 1, 10, 9));
    expect(plan([sub(day: 9)], now), isEmpty); // due today, 9:00 already passed: the app shows it
    expect(plan([sub(day: 9)], DateTime(2027, 1, 9, 8)).single.$2, DateTime(2027, 1, 9, 9));
    expect(plan([sub(day: 5, paid: '2027-01')], now).single.$2, DateTime(2027, 2, 5, 9));
    expect(reminderId('a'), reminderId('a'));
    expect(reminderId('a'), isNot(reminderId('b')));
    expect(reminderBody.contains('VPN') || reminderBody.contains('CAMO'), isFalse);

    final r = MemoryReminders();
    paymentReminders = r;
    addTearDown(() => paymentReminders = NoReminders());
    final b = SubscriptionBook('w', store: MemorySubscriptionStore());
    await b.load();
    expect(r.scheduled, isEmpty);
    await b.put(Subscription(id: 'x', name: 'VPN', address: miner, amount: CamoAmount.tryParse('1')!, day: 28, start: DateTime(2099, 1, 28)));
    expect(r.scheduled.values.single, DateTime(2099, 1, 28, 9));
    await b.remove('x');
    expect(r.scheduled, isEmpty);
  });

  test('saved per wallet, survive a reload; broken data is ignored', () async {
    final store = MemorySubscriptionStore();
    final b = SubscriptionBook('w1', store: store);
    await b.load();
    await b.put(sub());
    await b.markPaid('a', DateTime(2027, 3, 11));
    final again = SubscriptionBook('w1', store: store);
    await again.load();
    expect(again.items.single.paidMonth, '2027-03');
    final other = SubscriptionBook('w2', store: store);
    await other.load();
    expect(other.items, isEmpty);
    await store.write('w3', 'not json');
    final broken = SubscriptionBook('w3', store: store);
    await broken.load();
    expect(broken.items, isEmpty);
  });

  testWidgets('add a subscription from home; it shows as due; Pay opens Send filled in; delete', (t) async {
    t.view.physicalSize = const Size(390, 844) * 3;
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    subscriptionStore = MemorySubscriptionStore();
    await t.pumpWidget(GhillieApp(wallet: DemoWallet(), showIntro: false));
    await t.pumpAndSettle();
    expect(find.text('None yet'), findsOneWidget);
    await t.tap(find.byKey(const Key('home-subscriptions')));
    await t.pumpAndSettle();
    expect(find.text('SUBSCRIPTIONS'), findsOneWidget);

    await t.tap(find.byKey(const Key('sub-add')));
    await t.pumpAndSettle();
    expect(find.textContaining('Then every month on the'), findsOneWidget);
    await t.tap(find.byKey(const Key('sub-date'))); // the calendar opens
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsNothing);
    await t.tap(find.byKey(const Key('sub-save')));
    await t.pump();
    expect(find.textContaining('Give it a name'), findsOneWidget);
    await t.enterText(find.byKey(const Key('sub-name')), 'VPN');
    await t.enterText(find.byKey(const Key('sub-address')), '44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A');
    await t.enterText(find.byKey(const Key('sub-amount')), '10');
    await t.tap(find.byKey(const Key('sub-save')));
    await t.pump();
    expect(find.textContaining('not a CAMO address'), findsOneWidget); // Monero address refused
    await t.enterText(find.byKey(const Key('sub-address')), miner);
    await t.tap(find.byKey(const Key('sub-save')));
    await t.pumpAndSettle();
    // the first payment date defaults to today, so it is due right away
    expect(find.textContaining('Then every month on the'), findsNothing);
    expect(find.text('VPN'), findsOneWidget);
    expect(find.text('DUE NOW'), findsOneWidget);

    await t.tap(find.text('Pay'));
    await t.pumpAndSettle();
    expect(find.text('SEND CAMO'), findsOneWidget);
    expect(find.text('10'), findsOneWidget); // amount filled in
    expect(find.textContaining(miner), findsWidgets);
    await t.tap(find.bySemanticsLabel('Back'));
    await t.pumpAndSettle();
    expect(find.text('DUE NOW'), findsOneWidget); // not sent, so still due

    await t.tap(find.text('VPN'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('sub-delete')));
    await t.pumpAndSettle();
    expect(find.text('VPN'), findsNothing);
    await t.tap(find.byIcon(Icons.chevron_left));
    await t.pumpAndSettle();
    expect(find.text('None yet'), findsOneWidget);
  });

  testWidgets('a paid subscription shows its next date and "Pay now"', (t) async {
    t.view.physicalSize = const Size(390, 844) * 3;
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final book = SubscriptionBook('w', store: MemorySubscriptionStore());
    await book.load();
    await book.put(sub(day: 5, paid: '2027-01'));
    await t.pumpWidget(MaterialApp(
        home: SubscriptionsScreen(wallet: DemoWallet(), book: book, now: () => DateTime(2027, 1, 20))));
    await t.pumpAndSettle();
    expect(find.textContaining('Next: Feb 5'), findsOneWidget);
    expect(find.textContaining('paid this month'), findsOneWidget);
    expect(find.text('Pay now'), findsOneWidget);
  });

  testWidgets('locked while the payment goes out: still marked paid, so it is not paid twice', (t) async {
    t.view.physicalSize = const Size(600, 1000) * 3 /* wide: the test font is wider than the app's */;
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final book = SubscriptionBook('w', store: MemorySubscriptionStore()), wallet = _SlowWallet();
    await book.load();
    await book.put(sub(day: 5));
    await t.pumpWidget(MaterialApp(home: SubscriptionsScreen(wallet: wallet, book: book, now: () => DateTime(2027, 1, 20))));
    await t.pumpAndSettle();
    await t.tap(find.text('Pay'));
    await t.pumpAndSettle();
    await t.tap(find.text('REVIEW SEND'));
    await t.pumpAndSettle();
    await t.tap(find.text('Send'));
    await t.pump(const Duration(seconds: 1));
    await t.pumpWidget(const SizedBox()); // the app locks: every screen goes
    book.dispose();
    wallet.sent.complete('txid');
    await t.pump();
    expect(book.items.single.paidMonth, '2027-01');
  });
}
