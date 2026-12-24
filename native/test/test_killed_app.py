#!/usr/bin/env python3
"""A wallet whose app is killed before its first save must still find payments made before it is opened again.
Runs on a private regtest chain:  python3 native/test/test_killed_app.py <libcamo_wallet.so> <dir with camod>"""
import ctypes as C, json, os, subprocess, sys, tempfile, time, urllib.request

LIB, CAMOD = os.path.abspath(sys.argv[1]), os.path.join(sys.argv[2], 'camod')
RPC, NODE = 28641, '127.0.0.1:28649'


def lib():
    l = C.CDLL(LIB)
    P, S = C.c_void_p, C.c_char_p
    for f, r, a in (('create', P, [S, S, S, C.c_int]), ('open', P, [S, S, C.c_int]), ('seed', S, [P]), ('address', S, [P, C.c_uint32]),
                    ('restore_seed', P, [S, S, S, C.c_int, C.c_uint64]), ('connect', C.c_int, [P, S, C.c_int]),
                    ('refresh_now', C.c_int, [P]), ('balance', C.c_uint64, [P]), ('restore_height', C.c_uint64, [P])):
        g = getattr(l, 'camo_wallet_' + f); g.restype = r; g.argtypes = a
    return l


def child(what, path, seed):
    """One run of the app. It ends with os._exit: no close, no save, like a killed app."""
    l = lib()
    if what == 'create':
        w = l.camo_wallet_create(path.encode(), b'pw', b'English', 0)
    elif what == 'restore':
        w = l.camo_wallet_restore_seed(path.encode(), b'pw', seed.encode(), 0, 0)
    else:
        w = l.camo_wallet_open(path.encode(), b'pw', 0)
    out = {'seed': l.camo_wallet_seed(w).decode(), 'address': l.camo_wallet_address(w, 0).decode()}
    if what == 'open':
        l.camo_wallet_connect(w, NODE.encode(), 0)
        l.camo_wallet_refresh_now(w)
        out['balance'] = l.camo_wallet_balance(w)
    print(json.dumps(out), flush=True)
    os._exit(0)


def app(what, path, seed=''):
    r = subprocess.run([sys.executable, __file__, LIB, sys.argv[2], what, path, seed], capture_output=True, text=True, timeout=60)
    return json.loads(r.stdout.strip().splitlines()[-1])


def mine(n, address):
    body = {'jsonrpc': '2.0', 'id': 0, 'method': 'generateblocks', 'params': {'amount_of_blocks': n, 'wallet_address': address, 'starting_nonce': 0}}
    o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    r = json.load(o.open(f'http://127.0.0.1:{RPC}/json_rpc', json.dumps(body).encode(), 60))
    assert 'result' in r, r


if len(sys.argv) > 3:
    child(*sys.argv[3:6])
with tempfile.TemporaryDirectory() as d:
    node = subprocess.Popen([CAMOD, '--regtest', '--offline', '--fixed-difficulty', '1', '--data-dir', d + '/node', '--rpc-bind-port', str(RPC), '--p2p-bind-ip', '127.0.0.1',
                             '--p2p-bind-port', '28640', '--no-zmq', '--rpc-restricted-bind-port', NODE.split(':')[1], '--non-interactive'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(6)
        a = app('create', d + '/a')              # made without a connection, then killed
        mine(1, a['address']); mine(5, a['address'])  # paid before it is opened again (block 1 is CAMO's fixed allocation)
        got = app('open', d + '/a')['balance']
        app('restore', d + '/b', a['seed'])      # restored from its 25 words, then killed
        again = app('open', d + '/b')['balance']
    finally:
        node.kill(); node.wait()
print(f'created offline, killed, paid, opened: balance {got}\nrestored, killed, opened: balance {again}')
if not got or got != again:
    sys.exit('FAIL: the wallet skipped blocks with payments')
print('PASS: a killed app never hides payments')
