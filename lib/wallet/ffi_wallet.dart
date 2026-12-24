// Copyright (c) 2026, The CAMO Project. BSD-3-Clause, see LICENSE.
//
// WalletService backed by CAMO's real wallet library through native/camo_wallet_ffi (dart:ffi).
// The library's own background thread keeps the wallet in sync; this class polls it every 2 seconds.
// Every call that can wait for the node (connecting, polling, building and sending a payment, closing) runs on a
// background isolate, so a slow connection never freezes the screen. While a payment or node change runs, nothing else
// changes the wallet, polling pauses, and locking (dispose) lets it finish before the wallet closes, so the library
// never works on a wallet that is already freed.
import 'dart:async';
import 'dart:isolate';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'amount.dart';
import 'network.dart';
import 'vault.dart';
import 'wallet_service.dart';

typedef _P = Pointer<Void>;
typedef _S = Pointer<Utf8>;

class _Lib {
  final DynamicLibrary d;
  final String? path; // null = linked into the app (iOS)
  _Lib(this.path) : d = path == null ? DynamicLibrary.process() : DynamicLibrary.open(path);
  late final open = d.lookupFunction<_P Function(_S, _S, Int32), _P Function(_S, _S, int)>('camo_wallet_open');
  late final create = d.lookupFunction<_P Function(_S, _S, _S, Int32), _P Function(_S, _S, _S, int)>('camo_wallet_create');
  late final restoreSeed = d.lookupFunction<_P Function(_S, _S, _S, Int32, Uint64), _P Function(_S, _S, _S, int, int)>('camo_wallet_restore_seed');
  late final seed = d.lookupFunction<_S Function(_P), _S Function(_P)>('camo_wallet_seed');
  late final close = d.lookupFunction<Int32 Function(_P, Int32), int Function(_P, int)>('camo_wallet_close');
  late final exists = d.lookupFunction<Int32 Function(_S), int Function(_S)>('camo_wallet_exists');
  late final lastError = d.lookupFunction<_S Function(), _S Function()>('camo_last_error');
  late final error = d.lookupFunction<_S Function(_P), _S Function(_P)>('camo_wallet_error');
  late final address = d.lookupFunction<_S Function(_P, Uint32), _S Function(_P, int)>('camo_wallet_address');
  late final numSub = d.lookupFunction<Uint32 Function(_P), int Function(_P)>('camo_wallet_num_subaddresses');
  late final addSub = d.lookupFunction<Int32 Function(_P, _S), int Function(_P, _S)>('camo_wallet_add_subaddress');
  late final subLabel = d.lookupFunction<_S Function(_P, Uint32), _S Function(_P, int)>('camo_wallet_subaddress_label');
  late final setSubLabel = d.lookupFunction<Int32 Function(_P, Uint32, _S), int Function(_P, int, _S)>('camo_wallet_set_subaddress_label');
  late final connect = d.lookupFunction<Int32 Function(_P, _S, Int32), int Function(_P, _S, int)>('camo_wallet_connect');
  late final startRefresh = d.lookupFunction<Int32 Function(_P), int Function(_P)>('camo_wallet_start_refresh');
  late final height = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_height');
  late final daemonHeight = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_daemon_height');
  late final restoreHeight = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_restore_height');
  late final connected = d.lookupFunction<Int32 Function(_P), int Function(_P)>('camo_wallet_connected');
  late final balance = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_balance');
  late final unlocked = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_unlocked_balance');
  late final store = d.lookupFunction<Int32 Function(_P), int Function(_P)>('camo_wallet_store');
  late final histRefresh = d.lookupFunction<Int32 Function(_P), int Function(_P)>('camo_wallet_history_refresh');
  late final histCount = d.lookupFunction<Int32 Function(_P), int Function(_P)>('camo_wallet_history_count');
  late final histRow = d.lookupFunction<_S Function(_P, Int32), _S Function(_P, int)>('camo_wallet_history_row');
  late final valid = d.lookupFunction<Int32 Function(_S, Int32), int Function(_S, int)>('camo_address_valid');
  late final prepare = d.lookupFunction<Int32 Function(_P, _S, Uint64, Int32, Int32), int Function(_P, _S, int, int, int)>('camo_wallet_prepare');
  late final prepFee = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_prepared_fee');
  late final prepAmount = d.lookupFunction<Uint64 Function(_P), int Function(_P)>('camo_wallet_prepared_amount');
  late final commit = d.lookupFunction<_S Function(_P), _S Function(_P)>('camo_wallet_commit');
  late final discard = d.lookupFunction<Void Function(_P), void Function(_P)>('camo_wallet_discard');
  late final _wipe = d.lookupFunction<Void Function(), void Function()>('camo_wipe_strings');

  /// The 25 seed words; the library's copy is overwritten as soon as Dart has read it.
  List<String> seedWords(_P w) {
    final words = seed(w).toDartString().split(' ');
    try {
      _wipe();
    } on ArgumentError {
      // an older engine without camo_wipe_strings
    }
    return words;
  }
}

/// A password or seed words for one library call: overwritten before the memory is given back.
_S _secret(Arena a, String s) {
  final p = s.toNativeUtf8(allocator: a);
  final n = p.length;
  a.onReleaseAll(() => p.cast<Uint8>().asTypedList(n + 1).fillRange(0, n, 0));
  return p;
}

// Background-isolate halves of prepareSend/commitSend: plain values in and out (pointers as addresses).
String? _prepareOff(String? lib, int w, String address, int amount, int sweep, int priority) {
  final l = _Lib(lib);
  final ok = using((a) => l.prepare(Pointer.fromAddress(w), address.toNativeUtf8(allocator: a), amount, sweep, priority));
  if (ok == 1) return null;
  final e = l.lastError().toDartString();
  return e.contains('no connection to daemon')
      ? 'No answer from the node, so nothing was sent. Check your connection and try again.'
      : e;
}

(String?, String?) _commitOff(String? lib, int w) {
  final l = _Lib(lib);
  final r = l.commit(Pointer.fromAddress(w));
  return r == nullptr ? (null, l.lastError().toDartString()) : (r.toDartString(), null);
}

/// null = connected to that node (or waiting for it), else the error.
String? _connectOff(String? lib, int w, String node) {
  final l = _Lib(lib);
  final p = _P.fromAddress(w);
  if (using((a) => l.connect(p, node.toNativeUtf8(allocator: a), _untrusted)) != 1) return l.error(p).toDartString();
  l.startRefresh(p);
  return null;
}

typedef _State = ({bool connected, int height, int chain, int balance, int unlocked, List<String>? rows, bool saved});

/// The wallet's state now; the history rows only if the height is not [lastHeight]. With [save], the wallet file is
/// saved if the wallet is synced: iOS and Android can end the app at any time without a clean close.
_State _pollOff(String? lib, int w, int lastHeight, bool save) {
  final l = _Lib(lib);
  final p = _P.fromAddress(w);
  final connected = l.connected(p) == 1, chain = l.daemonHeight(p), height = l.height(p);
  List<String>? rows;
  if (height != lastHeight) {
    l.histRefresh(p);
    rows = [];
    for (var i = 0; i < l.histCount(p); i++) {
      final r = l.histRow(p, i);
      if (r != nullptr) rows.add(r.toDartString());
    }
  }
  final saved = save && connected && chain > 0 && height >= chain && l.store(p) == 1;
  return (saved: saved, connected: connected, height: height, chain: chain, balance: l.balance(p), unlocked: l.unlocked(p), rows: rows);
}

void _closeOff(String? lib, int w) => _Lib(lib).close(_P.fromAddress(w), 1);

// Started outside the class, so the closure sent to the isolate can never capture the wallet object (not sendable).
Future<String?> _connectBg(String? lib, int w, String node) => Isolate.run(() => _connectOff(lib, w, node));
Future<_State> _pollBg(String? lib, int w, int lastHeight, bool save) => Isolate.run(() => _pollOff(lib, w, lastHeight, save));
Future<void> _closeBg(String? lib, int w) => Isolate.run(() => _closeOff(lib, w));

// uint64 arrives as a Dart int (two's complement); convert to an unsigned BigInt
BigInt _u64(int v) => v >= 0 ? BigInt.from(v) : BigInt.from(v) + (BigInt.one << 64);
CamoAmount _amt(int v) => CamoAmount.atomic(_u64(v));
int _netCode(CamoNetwork n) => switch (n) { CamoNetwork.mainnet => 0, CamoNetwork.testnet => 1, CamoNetwork.stagenet => 2 };

/// Phones sync from a remote node, so it is never trusted: the wallet library then picks the decoys itself and
/// checks what the node sends, instead of letting the node choose them (which could expose the real spend).
const _untrusted = 0;

class FfiWallet extends WalletService {
  final _Lib _l;
  final _P _ptr;
  final String _path;
  bool _disposed = false, _freed = false;
  bool _off = false; // a background isolate is using the wallet
  int _jobs = 0;
  Future<void> _queue = Future.value();
  Future<void>? _polling;
  bool _saved = false; // the first sync since opening is on disk

  /// Locked wallets still finishing a payment or saving, by wallet file; opening the same file waits for them.
  static final Map<String, Completer<void>> _closing = {};
  static Future<void> closed(String path) => _closing[path]?.future ?? Future.value();

  _P get _w => _disposed ? throw StateError('The wallet was locked.') : _ptr;

  /// Runs jobs that change the wallet one after another; the wallet closes only when none is left.
  Future<T> _exclusive<T>(Future<T> Function() job) async {
    final before = _queue, done = Completer<void>();
    _queue = done.future;
    _jobs++;
    try {
      await before;
      return await job();
    } finally {
      done.complete();
      if (--_jobs == 0 && _disposed) _close();
    }
  }

  Future<T> _offMain<T>(Future<T> Function() run) async {
    _off = true; // no new poll starts
    try {
      await _polling;
      return await run();
    } finally {
      _off = false;
    }
  }

  void _close() {
    if (_freed) return; // a late call on a locked wallet must not close it twice
    _freed = true;
    // saves the file and waits for the library's own sync thread, so not on the screen's thread either
    _closeBg(_l.path, _ptr.address).whenComplete(() => _closing.remove(_path)?.complete());
  }

  @override
  Future<List<String>> seedWords() async => _l.seedWords(_w);

  @override
  final CamoNetwork network;
  @override
  final String walletName;
  String nodeAddress;
  void Function(String node)? onNodeChanged; // the vault remembers the choice
  Timer? _timer;
  late final Future<void> _connecting;
  SyncState _sync;
  CamoAmount _bal = CamoAmount.zero, _unl = CamoAmount.zero;
  List<TxRecord> _txs = const [];
  int _lastHeight = -1;

  FfiWallet._(this._l, this._ptr, this._path, this.network, this.walletName, this.nodeAddress)
      : _sync = SyncState(connected: false, walletHeight: 0, chainHeight: 0, nodeLabel: nodeAddress);

  /// Opens the wallet at [path], or creates it if there is none (empty password: development and tests only).
  static Future<FfiWallet> openOrCreate({required String libPath, required String path, required CamoNetwork network, required String node}) async {
    final l = _Lib(libPath);
    await closed(path);
    final w = using((a) {
      final p = path.toNativeUtf8(allocator: a), pw = ''.toNativeUtf8(allocator: a);
      return l.exists(p) == 1 ? l.open(p, pw, _netCode(network)) : l.create(p, pw, 'English'.toNativeUtf8(allocator: a), _netCode(network));
    });
    final fw = _start(l, w, path, network, node);
    await fw._connecting;
    return fw;
  }

  /// Connects in the background: the wallet opens at once, also without a connection. A new wallet waits for
  /// [_connecting], because its restore height (printed on the recovery sheet) comes from the node.
  static FfiWallet _start(_Lib l, _P w, String path, CamoNetwork network, String node) {
    if (w == nullptr) throw StateError(l.lastError().toDartString());
    final fw = FfiWallet._(l, w, path, network, path.split('/').last, node);
    fw._connecting = fw._exclusive(() => fw._connect(node)).then((_) => fw._poll(), onError: (_) {});
    fw._timer = Timer.periodic(const Duration(seconds: 2), (_) => fw._poll());
    return fw;
  }

  /// Reads the wallet's state on a background isolate: asking the node can take 20 seconds on a bad connection, and
  /// the screen must stay usable. One at a time; a payment or node change waits for the one that is running.
  Future<void> _poll() => _polling ??= _pollOnce().whenComplete(() => _polling = null);

  Future<void> _pollOnce() async {
    if (_disposed || _off) return;
    _jobs++; // the wallet can't close under this call
    try {
      final last = _lastHeight;
      final r = await _pollBg(_l.path, _ptr.address, last, !_saved);
      _saved |= r.saved;
      if (_disposed) return;
      _sync = SyncState(connected: r.connected, walletHeight: r.height, chainHeight: r.chain, nodeLabel: nodeAddress);
      _bal = _amt(r.balance);
      _unl = _amt(r.unlocked);
      if (r.rows != null) {
        if (_lastHeight == last) _lastHeight = r.height; // else a payment asked for a fresh history meanwhile
        _txs = [
          for (final f in r.rows!.map((row) => row.split('|')))
            TxRecord(
              direction: f[0] == '0' ? TxDirection.incoming : TxDirection.outgoing,
              amount: CamoAmount.atomic(BigInt.parse(f[1])),
              fee: CamoAmount.atomic(BigInt.parse(f[2])),
              time: DateTime.fromMillisecondsSinceEpoch(int.parse(f[3]) * 1000),
              confirmations: int.parse(f[4]),
              label: f[6] == '1' ? 'Mining reward' : (f[0] == '0' ? 'Received' : 'Sent'),
              txid: f[5],
            ),
        ]..sort((a, b) => b.time.compareTo(a.time));
      }
      notifyListeners();
    } finally {
      if (--_jobs == 0 && _disposed) _close();
    }
  }

  @override
  bool get isDemo => false;
  @override
  int? get libraryRestoreHeight {
    if (_disposed) return null;
    try {
      return _l.restoreHeight(_w);
    } on ArgumentError {
      return null; // an older engine without camo_wallet_restore_height
    }
  }
  @override
  CamoAmount get balance => _bal;
  @override
  CamoAmount get unlockedBalance => _unl;
  @override
  SyncState get sync => _sync;
  @override
  List<TxRecord> get transactions => _txs;
  @override
  List<ReceiveAddress> get receiveAddresses => [
        for (var i = 0; !_disposed && i < _l.numSub(_w); i++)
          ReceiveAddress(i, _l.address(_w, i).toDartString(), i == 0 ? 'Primary address' : _l.subLabel(_w, i).toDartString()),
      ];

  @override
  Future<ReceiveAddress> newReceiveAddress(String label) => _exclusive(() async {
        using((a) => _l.addSub(_w, label.toNativeUtf8(allocator: a)));
        _l.store(_w);
        notifyListeners();
        return receiveAddresses.last;
      });

  @override
  Future<void> renameReceiveAddress(int index, String label) => _exclusive(() async {
        using((a) => _l.setSubLabel(_w, index, label.toNativeUtf8(allocator: a)));
        _l.store(_w);
        notifyListeners();
      });

  @override
  bool isValidAddress(String address) => using((a) => _l.valid(address.toNativeUtf8(allocator: a), _netCode(network)) == 1);

  @override
  bool get canChangeNode => true;

  @override
  Future<void> changeNode(String node) => _exclusive(() async {
        await _connect(node);
        if (_disposed) throw StateError('The wallet was locked.');
        nodeAddress = node;
        onNodeChanged?.call(node);
        _poll();
      });

  Future<void> _connect(String node) async {
    final (lib, w) = (_l.path, _w.address);
    final err = await _offMain(() => _connectBg(lib, w, node));
    if (err != null) throw StateError(err);
  }

  String? _preparedKey; // which draft the library's pending transaction was built for
  (SendDraft, DateTime)? _prepared; // that draft, and when it was built

  static String _key(String address, CamoAmount amount, bool sweepAll, Priority p) => '$address|${amount.atomic}|$sweepAll|${p.name}';

  @override
  Future<SendDraft> prepareSend({required String address, required CamoAmount amount, required bool sweepAll, required Priority priority}) =>
      _exclusive(() => _prepare(address: address, amount: amount, sweepAll: sweepAll, priority: priority));

  Future<SendDraft> _prepare({required String address, required CamoAmount amount, required bool sweepAll, required Priority priority}) async {
    if (!isValidAddress(address)) {
      // estimate only: a fee guess for the form before an address is entered
      return SendDraft(address: address, amount: amount, sweepAll: sweepAll, priority: priority, fee: CamoAmount.tryParse('0.0013')!);
    }
    // the form just built this very payment for its fee: don't make a slow connection do it all again
    if (_prepared case (final d, final at)
        when !sweepAll && _preparedKey == _key(address, amount, false, priority) && DateTime.now().difference(at) < const Duration(minutes: 1)) {
      return d;
    }
    final pr = switch (priority) { Priority.low => 1, Priority.normal => 2, Priority.fast => 3 };
    final (lib, w, amt, sweep) = (_l.path, _w.address, amount.atomic.toUnsigned(64).toInt(), sweepAll ? 1 : 0);
    _preparedKey = null;
    final err = await _offMain(() => Isolate.run(() => _prepareOff(lib, w, address, amt, sweep, pr)));
    if (_disposed) throw StateError('The wallet was locked. Nothing was sent.');
    if (err != null) throw StateError(err);
    final draft = SendDraft(address: address, amount: _amt(_l.prepAmount(_w)), sweepAll: sweepAll, priority: priority, fee: _amt(_l.prepFee(_w)));
    // keyed on the draft as shown for review (for "Send max" that is the swept amount, not the 0 typed in)
    _preparedKey = _key(address, draft.amount, sweepAll, priority);
    _prepared = (draft, DateTime.now());
    return draft;
  }

  @override
  Future<String> commitSend(SendDraft draft) => _exclusive(() => _commit(draft));

  Future<String> _commit(SendDraft draft) async {
    // broadcast exactly the transaction that was reviewed; rebuild only if the library's pending transaction is for
    // another draft, and never send more than was reviewed: a rebuilt "Send max" sweeps the balance as it is now
    if (_preparedKey != _key(draft.address, draft.amount, draft.sweepAll, draft.priority)) {
      final again = await _prepare(address: draft.address, amount: draft.amount, sweepAll: draft.sweepAll, priority: draft.priority);
      if (again.amount.atomic != draft.amount.atomic || again.fee.atomic > draft.fee.atomic) {
        _preparedKey = null;
        throw StateError('The payment changed since you reviewed it (your balance or the fee moved). Nothing was sent. Please review it again.');
      }
    }
    final (lib, w) = (_l.path, _w.address);
    final (txid, err) = await _offMain(() => Isolate.run(() => _commitOff(lib, w)));
    _preparedKey = null;
    if (txid == null) throw StateError(err ?? 'send failed');
    _lastHeight = -1;
    _poll();
    return txid;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _closing[_path] = Completer<void>();
    if (_jobs == 0) _close(); // else the last running job closes it
    super.dispose();
  }
}

/// The device's wallet file through the real library. [node] is the CAMO node to sync from (host:port).
class FfiVault extends WalletVault {
  final _Lib _l;
  final String path;
  final CamoNetwork network;
  @override
  final bool askNode;
  String _node;

  /// [libPath] null = the library is linked into the app itself (iOS). The chosen node is remembered in `<path>.node`.
  /// [defaultNode] is suggested in the node field until the user picks one.
  FfiVault({String? libPath, required this.path, required this.network, String? node, String defaultNode = '', this.askNode = false})
      : _l = _Lib(libPath),
        _node = node ?? (_readNode(path).isEmpty ? defaultNode : _readNode(path));

  static String _readNode(String path) {
    try {
      return File('$path.node').readAsStringSync().trim();
    } catch (_) {
      return '';
    }
  }

  @override
  String get node => _node;
  @override
  set node(String v) {
    _node = v.trim();
    try {
      File('$path.node').writeAsStringSync(_node);
    } catch (_) {}
  }

  @override
  bool get hasWallet => using((a) => _l.exists(path.toNativeUtf8(allocator: a)) == 1);

  @override
  Future<(WalletService, List<String>)> create(String password) async {
    await FfiWallet.closed(path);
    final w = using((a) => _l.create(path.toNativeUtf8(allocator: a), _secret(a, password),
        'English'.toNativeUtf8(allocator: a), _netCode(network)));
    if (w == nullptr) throw StateError(_l.lastError().toDartString());
    final words = _l.seedWords(w);
    final fw = _wire(FfiWallet._start(_l, w, path, network, node));
    await fw._connecting;
    return (fw as WalletService, words);
  }

  @override
  Future<WalletService> restore(List<String> words, String password, int restoreHeight) async {
    await FfiWallet.closed(path);
    final w = using((a) => _l.restoreSeed(path.toNativeUtf8(allocator: a), _secret(a, password),
        _secret(a, words.join(' ')), _netCode(network), restoreHeight));
    if (w == nullptr) throw StateError(_l.lastError().toDartString());
    return _wire(FfiWallet._start(_l, w, path, network, node));
  }

  @override
  Future<WalletService> open(String password) async {
    await FfiWallet.closed(path); // locked during a payment: it finishes and saves first
    final w = using((a) => _l.open(path.toNativeUtf8(allocator: a), _secret(a, password), _netCode(network)));
    if (w == nullptr) {
      final e = _l.lastError().toDartString();
      if (e.toLowerCase().contains('password')) throw const WrongPassword();
      throw StateError(e);
    }
    return _wire(FfiWallet._start(_l, w, path, network, node));
  }

  FfiWallet _wire(FfiWallet w) => w..onNodeChanged = (n) => node = n;
}
