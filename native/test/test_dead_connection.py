#!/usr/bin/env python3
"""A phone's network can drop a connection without a word. The wallet must notice, reconnect and never pay twice.
Runs on a private regtest chain in its own network namespace (needs root, Linux and iptables):
  python3 native/test/test_dead_connection.py <libcamo_wallet.so> <dir with camod> [review|send|slow|plain ...]"""
import ctypes as C, json, os, socket, struct, subprocess, sys, tempfile, threading, time, urllib.request

LIB, CAMOD = os.path.abspath(sys.argv[1]), os.path.join(sys.argv[2], 'camod')
RPC, NODE, SLOW, CUT = 28641, 28649, 28749, 28750
CAMO = 10**12


def start(case):
    return subprocess.Popen(['unshare', '-n', sys.executable, __file__, LIB, sys.argv[2], '--in', case], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def check(ok, what):
    print(('ok: ' if ok else 'FAIL: ') + what, flush=True)
    if not ok:
        raise SystemExit(1)


def rpc(path, body):
    o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    return json.load(o.open(f'http://127.0.0.1:{RPC}/{path}', json.dumps(body).encode(), 60))


def mine(n, address):
    r = rpc('json_rpc', {'jsonrpc': '2.0', 'id': 0, 'method': 'generateblocks', 'params': {'amount_of_blocks': n, 'wallet_address': address, 'starting_nonce': 0}})
    assert 'result' in r, r


def drop(replies_only):
    """Every connection open now goes silent: no packet gets through and nobody is told. New connections work."""
    ports = set()
    for line in open('/proc/net/tcp').read().splitlines()[1:]:
        f = line.split()
        if f[3] == '01' and int(f[2].split(':')[1], 16) == NODE:
            ports.add(int(f[1].split(':')[1], 16))
    assert ports, 'no open connection'
    for p in ports:
        subprocess.check_call(['iptables', '-A', 'INPUT', '-p', 'tcp', '--sport', str(NODE), '--dport', str(p), '-j', 'DROP'])
        if not replies_only:
            subprocess.check_call(['iptables', '-A', 'INPUT', '-p', 'tcp', '--sport', str(p), '--dport', str(NODE), '-j', 'DROP'])


def slow_line(rate, delay):
    def pump(a, b):
        try:
            while d := a.recv(1024):
                time.sleep(delay + len(d) / rate)
                b.sendall(d)
        except OSError:
            pass
        a.close(); b.close()

    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', SLOW)); s.listen(20)
    while True:
        c, _ = s.accept(); u = socket.create_connection(('127.0.0.1', NODE))
        for p in ((c, u), (u, c)):
            threading.Thread(target=pump, args=p, daemon=True).start()


def plain_cut(seen):
    """A strict network that resets every unencrypted connection and every TLS hello that names a bare
    IP address as its server name, and here also the first good one."""
    def pump(a, b):
        try:
            while d := a.recv(4096):
                b.sendall(d)
        except OSError:
            pass
        a.close(); b.close()

    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', CUT)); s.listen(20)
    while True:
        c, _ = s.accept(); first = c.recv(4096); seen.append(first[:1] == b'\x16' and b'127.0.0.1' not in first)
        if len(seen) == 1 or not seen[-1]:
            c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0)); c.close(); continue
        u = socket.create_connection(('127.0.0.1', NODE)); u.sendall(first)
        for p in ((c, u), (u, c)):
            threading.Thread(target=pump, args=p, daemon=True).start()


def run(case):
    import fcntl
    with socket.socket() as s:  # loopback up in the new namespace
        fcntl.ioctl(s, 0x8914, struct.pack('16sh', b'lo', 0x49))
    l = C.CDLL(LIB); P, S = C.c_void_p, C.c_char_p
    for f, r, a in (('create', P, [S, S, S, C.c_int]), ('address', S, [P, C.c_uint32]), ('connect', C.c_int, [P, S, C.c_int]), ('refresh_now', C.c_int, [P]),
                    ('unlocked_balance', C.c_uint64, [P]), ('balance', C.c_uint64, [P]), ('prepare', C.c_int, [P, S, C.c_uint64, C.c_int, C.c_int]), ('commit', S, [P])):
        g = getattr(l, 'camo_wallet_' + f); g.restype = r; g.argtypes = a
    l.camo_last_error.restype = S
    d = tempfile.mkdtemp()
    node = subprocess.Popen([CAMOD, '--regtest', '--offline', '--fixed-difficulty', '1', '--data-dir', d + '/n', '--rpc-bind-port', str(RPC), '--p2p-bind-ip', '127.0.0.1',
                             '--p2p-bind-port', '28640', '--no-zmq', '--rpc-restricted-bind-port', str(NODE), '--non-interactive'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(60):
            try:
                rpc('get_height', {}); break
            except OSError:
                time.sleep(.5)
        time.sleep(1)
        a = l.camo_wallet_create((d + '/a').encode(), b'pw', b'English', 0); b = l.camo_wallet_create((d + '/b').encode(), b'pw', b'English', 0)
        A, B = l.camo_wallet_address(a, 0), l.camo_wallet_address(b, 0)
        for w in (a, b):
            l.camo_wallet_connect(w, f'127.0.0.1:{NODE}'.encode(), 0)
        for n in (1, 40, 40):  # enough coins of its own and decoys
            mine(n, A.decode())
        for _ in range(45):  # the library remembers the node's old height for a while
            l.camo_wallet_refresh_now(a)
            if l.camo_wallet_unlocked_balance(a):
                break
            time.sleep(1)
        check(l.camo_wallet_unlocked_balance(a) > 10 * CAMO, f'synced, {l.camo_wallet_unlocked_balance(a) / CAMO:.2f} unlocked')
        if case == 'slow':
            threading.Thread(target=slow_line, args=(4000, .35), daemon=True).start()
            time.sleep(.5)
            l.camo_wallet_connect(a, f'127.0.0.1:{SLOW}'.encode(), 0)
        if case == 'plain':
            seen = []
            threading.Thread(target=plain_cut, args=(seen,), daemon=True).start()
            time.sleep(.5)
            l.camo_wallet_connect(a, f'127.0.0.1:{CUT}'.encode(), 0)
            ok = any(l.camo_wallet_connected(a) == 1 or time.sleep(1) for _ in range(10))
            check(ok, 'connected after the first try was cut')
        if case == 'review':
            drop(False)
        t = time.time(); ok = l.camo_wallet_prepare(a, B, 5 * CAMO, 0, 2); took = time.time() - t
        check(ok == 1, f'review ready after {took:.1f} s' + ('' if ok else ': ' + l.camo_last_error().decode()))
        check(took < (150 if case == 'slow' else 45), 'in time')
        if case == 'send':
            drop(True)
        t = time.time(); txid = l.camo_wallet_commit(a); took = time.time() - t
        check(bool(txid), f'sent after {took:.1f} s' + ('' if txid else ': ' + l.camo_last_error().decode()))
        check(took < 45, 'in time')
        pool = [t['id_hash'] for t in rpc('get_transaction_pool', {}).get('transactions', [])]
        check(pool == [txid.decode()], 'exactly this one payment is on the network')
        mine(2, A.decode())
        for _ in range(45):
            l.camo_wallet_refresh_now(b)
            if l.camo_wallet_balance(b):
                break
            time.sleep(1)
        check(l.camo_wallet_balance(b) == 5 * CAMO, 'the receiver got exactly 5')
        if case == 'plain':
            check(all(seen), f'all {len(seen)} connections were encrypted, no address in the hello')
        print('PASS: ' + case, flush=True)
    finally:
        node.kill(); sys.stdout.flush()


if sys.argv[3:4] == ['--in']:
    try:
        run(sys.argv[4]); os._exit(0)
    except BaseException as e:
        print(repr(e), flush=True); os._exit(1)
cases = {c: start(c) for c in sys.argv[3:] or ('review', 'send', 'slow', 'plain')}  # side by side
bad = 0
for c, p in cases.items():
    out = '\n'.join(x for x in p.communicate()[0].splitlines() if x[:4] != '2026' and x[:1] != '\x1b')
    print(f'--- {c}\n{out}'); bad |= p.returncode != 0
sys.exit('FAIL' if bad else 0)
