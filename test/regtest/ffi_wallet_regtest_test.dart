// Real-library test of FfiWallet; skipped unless native/test/run-regtest-dart.sh sets the environment.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghillie/wallet/amount.dart';
import 'package:ghillie/wallet/ffi_wallet.dart';
import 'package:ghillie/wallet/network.dart';
import 'package:ghillie/wallet/vault.dart';
import 'package:ghillie/wallet/wallet_service.dart';

void main() {
  final env = Platform.environment;
  final lib = env['CAMO_WALLET_LIB'], dir = env['CAMO_TEST_DIR'], node = env['CAMO_NODE'];
  final skip = lib == null || dir == null || node == null;

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 120; i++) {
      if (ok()) return;
      await Future.delayed(const Duration(seconds: 1));
    }
    fail('timed out waiting for $what');
  }

  test('FfiWallet sends 5 CAMO on regtest', () async {
    final stage = env['CAMO_STAGE']!;
    final a = await FfiWallet.openOrCreate(libPath: lib!, path: '$dir/a', network: CamoNetwork.mainnet, node: node!);
    final b = await FfiWallet.openOrCreate(libPath: lib, path: '$dir/b', network: CamoNetwork.mainnet, node: node);
    await until(() => a.sync.connected && a.sync.chainHeight > 0 && a.sync.walletHeight >= a.sync.chainHeight, 'sync');
    await until(() => b.sync.connected && b.sync.chainHeight > 0 && b.sync.walletHeight >= b.sync.chainHeight, 'sync B');
    if (stage == 'sync') {
      // switching nodes on a live wallet (Settings > Node): reconnect to the full port, then back
      await a.changeNode(node.replaceFirst(':19749', ':19741'));
      await until(() => a.sync.connected && a.sync.nodeLabel.endsWith(':19741'), 'node switch');
      await a.changeNode(node);
      await until(() => a.sync.connected, 'node switch back');
      stdout.writeln('node switch ok');
    }
    if (stage == 'create') {
      File('$dir/a.addr').writeAsStringSync(a.receiveAddresses.first.address);
      final r = await b.newReceiveAddress('From Alice');
      File('$dir/b.addr').writeAsStringSync(r.address);

      // vault: create with a password, wrong password refused, right one opens, the 25 words restore the same wallet
      final v = FfiVault(libPath: lib, path: '$dir/c', network: CamoNetwork.mainnet, node: node);
      expect(v.hasWallet, isFalse);
      final (c, words) = await v.create('correct horse');
      expect(words.length, 25);
      final addr = c.receiveAddresses.first.address;
      c.dispose();
      expect(v.hasWallet, isTrue);
      await expectLater(v.open('wrong password'), throwsA(isA<WrongPassword>()));
      final c2 = await v.open('correct horse');
      expect(c2.receiveAddresses.first.address, addr);
      c2.dispose();
      final d = await FfiVault(libPath: lib, path: '$dir/d', network: CamoNetwork.mainnet, node: node).restore(words, 'another one', 0);
      expect(d.receiveAddresses.first.address, addr);
      d.dispose();
      stdout.writeln('vault ok');
    } else if (stage == 'send') {
      await until(() => a.unlockedBalance > CamoAmount.tryParse('10')!, 'unlocked funds');
      final to = File('$dir/b.addr').readAsStringSync();
      expect(a.isValidAddress(to), isTrue);
      final draft = await a.prepareSend(address: to, amount: CamoAmount.tryParse('5')!, sweepAll: false, priority: Priority.normal);
      stdout.writeln('fee ${draft.fee.toPlain()}');
      final txid = await a.commitSend(draft);
      expect(txid.length, 64);
      stdout.writeln('txid $txid');
    } else if (stage == 'check') {
      await until(() => b.balance == CamoAmount.tryParse('5')!, 'B balance 5');
      final t = b.transactions.first;
      expect(t.direction, TxDirection.incoming);
      expect(t.amount, CamoAmount.tryParse('5')!);
      expect(b.receiveAddresses.last.label, 'From Alice');
      stdout.writeln('B balance ${b.balance.toPlain()}');
    }
    if (stage == 'lock') {
      // auto-lock in the middle of a payment: the wallet closes only after the library is done, and unlock waits
      final to = File('$dir/b.addr').readAsStringSync(), v = FfiVault(libPath: lib, path: '$dir/a', network: CamoNetwork.mainnet, node: node);
      final one = CamoAmount.tryParse('1')!;
      WalletService w = a;
      for (var i = 0; i < 5; i++) {
        final p = w.prepareSend(address: to, amount: one, sweepAll: false, priority: Priority.normal);
        final refused = expectLater(p, throwsStateError);
        await Future.delayed(Duration(milliseconds: 5 + 10 * i));
        w.dispose();
        w = await v.open('');
        await refused;
        await until(() => w.sync.connected && w.sync.walletHeight >= w.sync.chainHeight && w.unlockedBalance > one, 'sync after unlock');
      }
      final draft = await w.prepareSend(address: to, amount: one, sweepAll: false, priority: Priority.normal);
      final sent = w.commitSend(draft);
      await Future.delayed(const Duration(milliseconds: 5));
      w.dispose();
      expect((await sent).length, 64);
      final again = await v.open('');
      expect(again.receiveAddresses, isNotEmpty);
      again.dispose();
      b.dispose();
      await FfiWallet.closed('$dir/a');
      await FfiWallet.closed('$dir/b');
      stdout.writeln('lock during a payment ok');
      return;
    }
    a.dispose();
    b.dispose();
    await FfiWallet.closed('$dir/a'); // saving runs in the background
    await FfiWallet.closed('$dir/b');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));
}
