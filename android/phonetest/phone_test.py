#!/usr/bin/env python3
# Copyright (c) 2026, The CAMO Project. BSD-3-Clause, see LICENSE.
"""Uses the real release app on a simulated Android phone the way a person would (CI: .github/workflows/android-phone.yml).

  phone_test.py <signed apk> <folder with camod + camo-wallet-rpc> <work folder>

On a private practice chain: create a wallet, check the 25 words are protected, sync, receive 5 CAMO, send 1 CAMO, lock and
unlock, survive a restart. Then with a new wallet: sync from CAMO's public phone node. The words are never printed.
"""
import re, subprocess, sys, time
import xml.etree.ElementTree as ET
from chain import Chain, RPC, until

APP, PW, COIN = 'org.camocoin.ghillie', 'practice-only-1', 10**12


def adb(*a, timeout=60, binary=False):
    r = subprocess.run(['adb', *a], capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL)
    return r.stdout if binary else r.stdout.decode(errors='replace')


def step(t):
    print(f'\n== {time.strftime("%H:%M:%S")} {t}', flush=True)


class Phone:
    secret = False  # the 25 words are on screen: print nothing from it

    def nodes(self):
        """What is on screen: (text, class, (x1, y1, x2, y2), enabled, checked), top to bottom."""
        for _ in range(8):
            adb('shell', 'rm', '-f', '/data/local/tmp/ui.xml')
            adb('shell', 'uiautomator', 'dump', '/data/local/tmp/ui.xml')
            x = adb('exec-out', 'cat', '/data/local/tmp/ui.xml', binary=True)
            try:
                root = ET.fromstring(x)
                break
            except ET.ParseError:  # the screen was moving
                time.sleep(1)
        else:
            return []
        out = []
        for n in root.iter('node'):
            t = '\n'.join(s for s in (n.get('text'), n.get('content-desc'), n.get('hint')) if s)
            b = tuple(map(int, re.findall(r'\d+', n.get('bounds', '[0,0][0,0]'))))
            if b[2] > b[0] and b[3] > b[1]:
                out.append((t, n.get('class', ''), b, n.get('enabled') == 'true', n.get('checked') == 'true'))
        return sorted(out, key=lambda n: (n[2][1], n[2][0]))

    def text(self):
        return '\n'.join(n[0] for n in self.nodes() if n[0])

    def find(self, want, scroll=True, seconds=60):
        """The smallest thing on screen whose text matches; scrolls down for it."""
        end, i = time.time() + seconds, 0
        while time.time() < end:
            hits = [n for n in self.nodes() if re.search(want, n[0], re.M)]
            if hits:
                return min(hits, key=lambda n: (n[2][2] - n[2][0]) * (n[2][3] - n[2][1]))
            if scroll:
                i += 1
                self.swipe(up=i % 6 < 3)
            time.sleep(1)
        self.fail(f'not on screen: {want}')

    def fail(self, why):
        print('--- on screen ---\n' + ('(the 25 words: not shown)' if self.secret else self.text()))
        raise AssertionError(why)

    def swipe(self, up=True):
        w, h = self.size
        y1, y2 = (0.7, 0.4) if up else (0.4, 0.7)
        adb('shell', 'input', 'swipe', *map(str, (w // 2, int(h * y1), w // 2, int(h * y2), 400)))
        time.sleep(1)

    def tap_at(self, b):
        adb('shell', 'input', 'tap', str((b[0] + b[2]) // 2), str((b[1] + b[3]) // 2))
        time.sleep(1.5)

    def tap(self, want, **k):
        n = self.find(want, **k)
        if not n[3]:
            self.fail(f'disabled: {want}')
        self.tap_at(n[2])

    def type_into(self, i, s, clear=0, check=False):
        """Text field number i on screen (from the top). check: read it back (the simulator can drop characters)."""
        for _ in range(4):
            self._type(i, s, clear)
            if not check:
                return
            got = [n for n in self.nodes() if n[1].endswith('EditText')][i][0]
            if s in got.replace('\n', ''):
                return
            print(f'typed {len(s)} characters, the field holds fewer: typing again')
            clear = 120
        self.fail('could not type into the field')

    def _type(self, i, s, clear):
        f = [n for n in self.nodes() if n[1].endswith('EditText')]
        if len(f) <= i:
            self.fail(f'text field {i} missing ({len(f)} found)')
        self.tap_at(f[i][2])
        if clear:
            adb('shell', 'input', 'keyevent', '123', *['67'] * clear)
        for k in range(0, len(s), 12):
            adb('shell', "input text '" + s[k:k + 12].replace(' ', '%s') + "'")
            time.sleep(0.4)
        time.sleep(1)
        if 'mInputShown=true' in adb('shell', 'dumpsys', 'input_method'):
            adb('shell', 'input', 'keyevent', '111')  # closes the keyboard only
            time.sleep(1)

    def picture(self):
        """(colours, percent black) of a screenshot."""
        d = adb('exec-out', 'screencap', binary=True)[16:]
        px = [d[i:i + 3] for i in range(0, len(d) - 4, 4 * 997)]
        return len(set(px)), sum(max(p) == 0 for p in px) * 100 // max(1, len(px))

    def start(self):
        adb('shell', 'am', 'start', '-W', '-n', f'{APP}/.MainActivity')

    def pid(self):
        return adb('shell', 'pidof', APP).strip()

    def open(self):
        """Starts the app and gets past the crosshair."""
        self.size = tuple(map(int, re.findall(r'(\d+)x(\d+)', adb('shell', 'wm', 'size'))[-1]))
        for s in ('window_animation_scale', 'transition_animation_scale', 'animator_duration_scale'):
            adb('shell', 'settings', 'put', 'global', s, '1')
        self.start()
        time.sleep(25)
        print('crosshair picture (colours, % black):', self.picture(), 'app:', self.pid() or 'gone')
        # a screen that never stands still can't be read: from here on like a phone with "remove animations" on
        for s in ('window_animation_scale', 'transition_animation_scale', 'animator_duration_scale'):
            adb('shell', 'settings', 'put', 'global', s, '0')
        for i in range(24):
            t = self.text()
            if re.search('CREATE NEW WALLET|^UNLOCK$', t, re.M):
                return t
            if not self.pid():
                raise AssertionError('the app closed at the start')
            if re.search("isn't responding|keeps stopping", t):
                print('system message:', t)
                adb('shell', 'input', 'keyevent', '4')
            skip = [n for n in self.nodes() if n[0].strip() == 'Skip']
            w, h = self.size
            self.tap_at(skip[0][2] if skip else (0, 0, w, h))
            time.sleep(3)
        print('picture (colours, % black):', self.picture())
        self.fail('no first screen after the crosshair')

    def create(self, node=None):
        self.tap('CREATE NEW WALLET')
        self.find('Choose a password', scroll=False)
        fields = [n for n in self.nodes() if n[1].endswith('EditText')]
        print('fields:', [f[0] for f in fields])
        at = next((i for i, f in enumerate(fields) if ':39749' in f[0]), None)
        if at is None:
            self.fail('no node field with the public node in it')
        rest = [i for i in range(len(fields)) if i != at]
        if node:
            self.type_into(at, node, clear=40, check=True)
        for i in rest[:2]:
            self.type_into(i, PW)
        self.secret = True
        t0 = time.time()
        self.tap('^CREATE WALLET')
        self.find('Write them on paper, in order', scroll=False, seconds=120)
        print(f'wallet created in {time.time() - t0:.0f} s')
        colours, black = self.picture()
        print(f'screenshot of the words screen: {colours} colours, {black}% black')
        # Android gives no picture at all, or a black one, while a protected window is open
        assert colours == 0 or black > 80, 'the 25 words can be photographed by other apps'
        assert 'SECURE' in re.search(APP + r'/\S+MainActivity[\s\S]*?fl=(.*)', adb('shell', 'dumpsys', 'window', 'windows'))[1], 'no FLAG_SECURE'
        words = {}
        for _ in range(6):
            for n in self.nodes():
                for i, w in re.findall(r'^\s*(\d{1,2}) ([a-z]+)$', n[0], re.M):
                    words[int(i)] = w
            if len(words) == 25:
                break
            self.swipe()
        assert sorted(words) == list(range(1, 26)), f'read only {len(words)} of 25 words'
        box = self.find('I have all 25 words on paper')
        self.tap_at((box[2][0], box[2][1], box[2][2], box[2][3]))
        self.tap('^CONTINUE')
        self.find('Check your paper', scroll=False)
        asked = [int(x) for x in re.findall(r'Word #(\d+)', self.text())]
        asked = list(dict.fromkeys(asked))
        if not asked and int(adb('shell', 'getprop', 'ro.build.version.sdk')) < 36:
            # before Android 16 the screen reader tool does not show a field's label: open the saved wallet instead
            print('word check: labels not readable here, tested on Android 16; closing the app and unlocking')
            adb('shell', 'am', 'force-stop', APP)
            self.secret = False
            return self.unlock(node)
        assert len(asked) == 3, f'asked for {len(asked)} words'
        for i, w in enumerate(asked):
            self.type_into(i, words[w])
        self.tap('^OPEN WALLET')
        self.find('BALANCE', scroll=False, seconds=120)
        self.secret = False
        colours, black = self.picture()
        assert colours > 20 and black < 80, 'the home screen stays black after the words'

    def unlock(self, node=None):
        if not re.search('^UNLOCK$', self.open(), re.M):
            self.fail('the wallet is gone after a restart')
        f = self.field_texts()
        assert len(f) == 2, f'expected a node and a password field: {f}'
        if node and node not in f[0]:
            self.type_into(0, node, clear=40, check=True)
        self.type_into(1, PW)
        self.tap('^UNLOCK$')
        self.find('BALANCE', scroll=False, seconds=120)

    def field_texts(self):
        return [n[0] for n in self.nodes() if n[1].endswith('EditText')]

    def synced(self, least=0, seconds=240):
        def ok():
            t = self.text()
            m = re.search(r'Synced · (\S+) · block\s+([\d,. ]+)', t)
            ok.last = next((l for l in t.split('\n') if 'block' in l or 'No answer' in l), t[:300])
            return m and int(re.sub(r'\D', '', m[2])) >= least and m
        t0 = time.time()
        try:
            m = until(ok, 'Synced', seconds, 3)
        except AssertionError:
            self.fail(f'not synced; last seen: {ok.last}')
        print(f'{m[0].strip()} after {time.time() - t0:.0f} s')

    def balance(self, amount, seconds=180):
        try:
            until(lambda: re.search(rf'BALANCE {re.escape(amount)} CAMO', re.sub(r'\s+', ' ', self.text())), 'it', seconds, 3)
        except AssertionError:
            self.fail(f'balance is not {amount}')

    def back(self):
        adb('shell', 'input', 'keyevent', '4')
        time.sleep(2)


def main(apk, camo, work):
    p = Phone()
    step('private practice chain')
    c = Chain(camo, work)
    try:
        step('install')
        print(adb('install', '--abi', 'arm64-v8a', '-r', apk, timeout=300).strip())
        assert APP in adb('shell', 'pm', 'list', 'packages', APP), 'not installed'
        adb('shell', 'svc', 'power', 'stayon', 'true')
        adb('shell', 'settings', 'put', 'global', 'hide_error_dialogs', '0')
        step('first start')
        p.open()
        step('create a wallet')
        p.create(f'10.0.2.2:{RPC}')
        step('sync')
        p.synced(c.height() - 1)
        step('receive 5 CAMO')
        p.tap('^Receive$')
        p.find('camo:C', seconds=90)
        addr = re.search(r'camo:(C\w{94})', p.text())[1]
        p.back()
        txid = c.pay(addr, 5 * COIN)
        c.mine(12)  # 10 blocks until it can be spent
        p.find('BALANCE', scroll=False)
        p.balance('5.00')
        print('arrived:', txid[:16])
        p.synced(c.height() - 1)
        step('send 1 CAMO')
        to = c.new_address()
        p.tap('^Send$')
        p.type_into(0, to['address'], check=True)
        p.type_into(1, '1', check=True)
        p.tap('REVIEW SEND')
        p.find('CONFIRM SEND', scroll=False, seconds=120)
        t = p.text()
        assert to['address'] in t.replace('\n', '') and re.search(r'^1(\.0+)? CAMO', t, re.M), 'wrong confirmation: ' + t
        p.tap('^Send$', scroll=False)
        got = until(lambda: c.received(to['address_index']), 'the payment', 120, 3)
        c.mine(2)
        time.sleep(5)
        got = c.received(to['address_index'])
        assert [a for a, _ in got] == [COIN], f'expected exactly 1 CAMO once, got {got}'
        print('received exactly once:', got[0][1][:16])
        p.find('BALANCE', scroll=False)
        step('restart the app')
        adb('shell', 'am', 'force-stop', APP)
        p.unlock(f'10.0.2.2:{RPC}')
        p.synced(c.height() - 1)
        p.balance('3.99')  # 5 - 1 - fee
        step("CAMO's public phone node, new wallet")
        adb('shell', 'pm', 'clear', APP)
        p.open()
        p.create()
        p.synced(14000, 420)
        errors = [l for l in adb('logcat', '-d', '-b', 'crash').split('\n') if APP in l]
        assert not errors, errors
        print('\nALL PASS')
    except BaseException:
        print('--- picture (colours, % black):', p.picture(), 'app:', p.pid() or 'gone')
        print('--- crash log ---\n' + '\n'.join(adb('logcat', '-d', '-b', 'crash').split('\n')[-60:]))
        print('--- app log ---\n' + '\n'.join([l[:220] for l in adb('logcat', '-d').split('\n') if re.search(r'flutter|FATAL|Fatal|ANR in|ndk_translation: ', l) and ' init ' not in l][-40:]))
        raise
    finally:
        c.stop()


if __name__ == '__main__':
    main(*sys.argv[1:4])
