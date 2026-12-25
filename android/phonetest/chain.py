# Copyright (c) 2026, The CAMO Project. BSD-3-Clause, see LICENSE.
"""A private practice chain (regtest) with one paying wallet, for phone_test.py. No real coins, no real network."""
import json, os, subprocess, time, urllib.request

RPC, WRPC = 19741, 19744


def call(port, method, params=None, timeout=60):
    body = json.dumps({'jsonrpc': '2.0', 'id': 0, 'method': method, 'params': params or {}}).encode()
    req = urllib.request.Request(f'http://127.0.0.1:{port}/json_rpc', body, {'Content-Type': 'application/json'})
    r = json.load(urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=timeout))
    if 'error' in r:
        raise RuntimeError(f'{method}: {r["error"]}')
    return r['result']


def until(ok, what, seconds=60, step=1):
    end = time.time() + seconds
    while time.time() < end:
        try:
            v = ok()
            if v:
                return v
        except (OSError, RuntimeError):
            pass
        time.sleep(step)
    raise AssertionError(f'timed out waiting for {what}')


class Chain:
    def __init__(self, camo_dir, work):
        os.makedirs(work + '/node'), os.makedirs(work + '/wallet')
        log = open(work + '/chain.log', 'w')
        run = lambda *a: subprocess.Popen(a, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
        self.procs = [run(camo_dir + '/camod', '--regtest', '--offline', '--fixed-difficulty', '1', '--data-dir', work + '/node',
                          '--rpc-bind-port', str(RPC), '--non-interactive', '--log-file', work + '/node/camod.log')]
        until(lambda: call(RPC, 'get_info'), 'the node')
        self.procs.append(run(camo_dir + '/camo-wallet-rpc', '--daemon-address', f'127.0.0.1:{RPC}', '--trusted-daemon', '--rpc-bind-port', str(WRPC),
                              '--disable-rpc-login', '--wallet-dir', work + '/wallet', '--log-file', work + '/wallet.log'))
        until(lambda: call(WRPC, 'get_version'), 'the paying wallet')
        call(WRPC, 'create_wallet', {'filename': 'payer', 'password': '', 'language': 'English'})
        self.address = call(WRPC, 'get_address')['address']
        self.mine(90)
        call(WRPC, 'rescan_blockchain')
        until(lambda: call(WRPC, 'get_balance')['unlocked_balance'] > 10**13, 'coins to pay with')

    def mine(self, n):
        call(RPC, 'generateblocks', {'amount_of_blocks': n, 'wallet_address': self.address})

    def height(self):
        return call(RPC, 'get_info')['height']

    def pay(self, address, atomic):
        return call(WRPC, 'transfer', {'destinations': [{'address': address, 'amount': atomic}]})['tx_hash']

    def new_address(self):
        return call(WRPC, 'create_address', {'account_index': 0, 'label': 'from the phone'})

    def received(self, index):
        """Payments the phone sent to that address of ours: (atomic amount, txid)."""
        call(WRPC, 'refresh')
        t = call(WRPC, 'get_transfers', {'in': True, 'pool': True, 'account_index': 0, 'subaddr_indices': [index]})
        return [(x['amount'], x['txid']) for k in ('in', 'pool') for x in t.get(k, [])]

    def stop(self):
        for p in reversed(self.procs):
            p.terminate()
            p.wait(30)
