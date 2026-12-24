// Copyright (c) 2026, The CAMO Project. BSD-3-Clause, see LICENSE.
//
// Locking the app while a payment is being built or sent (reported by DeletedLeo, Dec 2026): the wallet must stay open
// until the background call is done, and only then close. Runs FfiWallet on test/fake_engine.c (needs a C compiler).
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghillie/wallet/amount.dart';
import 'package:ghillie/wallet/ffi_wallet.dart';
import 'package:ghillie/wallet/network.dart';
import 'package:ghillie/wallet/wallet_service.dart';

void main() {
  final dir = Directory.systemTemp.createTempSync('ghillie-fake');
  final lib = '${dir.path}/libfake.so';
  var built = false;
  try {
    final r = Process.runSync('cc', ['-shared', '-fPIC', '-Wall', '-Werror', '-o', lib, 'test/fake_engine.c']);
    built = r.exitCode == 0;
    if (!built) stderr.writeln(r.stderr);
  } on ProcessException {
    built = false; // no compiler here
  }
  tearDownAll(() => dir.deleteSync(recursive: true));
  // CI must run these: skipping is only for a computer without a compiler
  final skip = !built && Platform.environment['CI'] == null;

  int fake(String name) => DynamicLibrary.open(lib).lookupFunction<Int32 Function(), int Function()>('fake_$name')();
  FfiVault vault() => FfiVault(libPath: lib, path: '${dir.path}/w', network: CamoNetwork.stagenet, node: 'n:1');
  Future<SendDraft> prepare(WalletService w, [int amount = 5]) =>
      w.prepareSend(address: 'Cabc', amount: CamoAmount.atomic(BigInt.from(amount)), sweepAll: false, priority: Priority.normal);
  Future<void> tick() => Future.delayed(const Duration(milliseconds: 150));

  test('lock while a payment is prepared: it finishes, nothing is sent, unlock waits', () async {
    final w = await vault().open('pw');
    final p = expectLater(prepare(w), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Nothing was sent'))));
    await tick();
    w.dispose();
    expect(fake('is_open'), 1, reason: 'closed under the running call');
    final again = await vault().open('pw'); // the fake refuses to open a wallet file still in use
    await p;
    again.dispose();
    await tick();
    expect(fake('is_open'), 0);
    expect(fake('commits'), 0);
    expect(fake('bad'), 0);
  }, skip: skip);

  test('lock while a payment is sent: the txid still arrives, then the wallet closes', () async {
    final w = await vault().open('pw');
    final d = await prepare(w);
    final before = fake('commits');
    final sent = w.commitSend(d);
    await tick();
    w.dispose();
    w.dispose(); // twice is harmless
    expect(await sent, 'txid');
    await tick();
    expect(fake('commits'), before + 1);
    expect(fake('is_open'), 0);
    expect(fake('bad'), 0);
  }, skip: skip);

  test('lock before the rebuilt payment is sent: nothing goes out', () async {
    final w = await vault().open('pw');
    final d = await prepare(w);
    await prepare(w, 6); // another draft replaced it, so commitSend rebuilds first
    final before = fake('commits');
    final sent = expectLater(w.commitSend(d), throwsStateError);
    await tick();
    w.dispose();
    await sent;
    expect(fake('commits'), before);
    expect(fake('bad'), 0);
  }, skip: skip);

  test('two drafts, a new address and a node change at once run one after another', () async {
    final w = await vault().open('pw');
    final r = await Future.wait([prepare(w, 5), prepare(w, 6), w.newReceiveAddress('x'), w.changeNode('m:1')]);
    expect((r[0] as SendDraft).amount.atomic, BigInt.from(5));
    expect((r[1] as SendDraft).amount.atomic, BigInt.from(6));
    await Future.wait([prepare(w), Future.delayed(const Duration(seconds: 3))]); // polling runs during this
    w.dispose();
    expect(fake('bad'), 0);
  }, skip: skip);

  test('the review reuses the payment just built for the fee; another amount builds a new one', () async {
    final before = fake('prepares');
    final w = await vault().open('pw');
    await prepare(w, 31);
    await prepare(w, 31);
    expect(fake('prepares') - before, 1);
    final d = await prepare(w, 32);
    expect(fake('prepares') - before, 2);
    await w.commitSend(d);
    await prepare(w, 32); // sent: the same payment again is a new one
    expect(fake('prepares') - before, 3);
    w.dispose();
    await tick();
    expect(fake('bad'), 0);
  }, skip: skip);

  test('a locked wallet answers without touching the library; the seed copy is wiped', () async {
    final w = await vault().open('pw');
    expect(await w.seedWords(), ['one', 'two', 'three']);
    expect(fake('wiped'), 1);
    w.dispose();
    expect(w.receiveAddresses, isEmpty);
    expect(w.libraryRestoreHeight, isNull);
    await expectLater(w.seedWords(), throwsStateError);
    await expectLater(prepare(w), throwsStateError);
    await expectLater(w.newReceiveAddress('x'), throwsStateError);
    expect(fake('bad'), 0);
  }, skip: skip);

  test('a slow node never freezes the screen: opening, polling, a new node, locking and unlocking', () async {
    fake('slow'); // every answer takes 1.5 s
    var longest = Duration.zero;
    final sw = Stopwatch()..start();
    final t = Timer.periodic(const Duration(milliseconds: 10), (_) {
      if (sw.elapsed > longest) longest = sw.elapsed;
      sw.reset();
    });
    final w = await vault().open('pw');
    expect(w.sync.connected, isFalse); // open at once, still connecting
    await Future.delayed(const Duration(seconds: 4));
    expect(w.sync.synced, isTrue);
    await w.changeNode('m:1');
    await prepare(w);
    w.dispose();
    final again = await vault().open('pw'); // waits for the slow close
    again.dispose();
    fake('fast');
    await Future.delayed(const Duration(seconds: 4));
    t.cancel();
    expect(longest, lessThan(const Duration(milliseconds: 700)), reason: 'the screen stood still for $longest');
    expect(fake('is_open'), 0);
    expect(fake('bad'), 0);
  }, skip: skip);
}
