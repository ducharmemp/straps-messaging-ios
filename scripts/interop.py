import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer


class TestRelay(BaseHTTPRequestHandler):
    slots = {}
    envelopes = {}

    def log_message(self, *args):
        pass

    def reply(self, status, data=b'', **headers):
        self.send_response(status)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Content-Type', 'application/octet-stream')
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def dispatch(self):
        size = int(self.headers.get('Content-Length', 0))
        if not 0 <= size <= 65536:
            return self.reply(413)
        data = self.rfile.read(size)
        slot = re.fullmatch(r'/v1/pairing/([a-f0-9]{32})/([1-5])', self.path)
        if slot:
            return self.pair(*slot.groups(), data)
        route = re.fullmatch(r'/v1/mailboxes/([a-f0-9]{32})(?:/(latest|[a-f0-9]{32}))?', self.path)
        if not route or not re.fullmatch('Bearer [0-9a-f]{64}', self.headers.get('Authorization', '')):
            return self.reply(403)
        mailbox, item = route.groups()
        key = (mailbox, item == 'latest')
        if self.command == 'POST' and item and item != 'latest':
            self.envelopes[key] = (item, data, secrets.token_hex(16))
            return self.reply(201)
        if self.command == 'PUT' and item == 'latest':
            self.envelopes[key] = (self.headers['Message-Id'], data, None)
            return self.reply(204)
        if key not in self.envelopes:
            return self.reply(204 if self.command == 'GET' else 404)
        mid, envelope, ack = self.envelopes[key]
        if self.command == 'GET':
            headers = {'Message-Id': mid}
            if ack:
                headers['Ack-Token'] = ack
            return self.reply(200, envelope, **headers)
        if self.command == 'DELETE' and ack and self.headers.get('Ack-Token') == ack:
            del self.envelopes[key]
            return self.reply(204)
        self.reply(400)

    def pair(self, slot, index, data):
        if self.command == 'PUT' and index == '1' and slot not in self.slots:
            self.slots[slot] = (time.monotonic(), data[:32], {})
        if slot not in self.slots:
            return self.reply(404)
        start, digest, messages = self.slots[slot]
        headers = {'Slot-Expires-In': str(max(0, int(start + 270 - time.monotonic())))}
        if self.command == 'GET':
            return self.reply(200 if index in messages else 204, messages.get(index, b''), **headers)
        if self.command != 'PUT' or not 32 < len(data) <= 4128:
            return self.reply(400)
        if index != '1' and hashlib.sha256(data[:32]).digest() != digest:
            return self.reply(403)
        if index in messages:
            return self.reply(204 if index != '1' and data[32:] == messages[index] else 409, **headers)
        messages[index] = data[32:]
        self.reply(201, **headers)

    do_GET = do_POST = do_PUT = do_DELETE = dispatch


def stop(child):
    if child.poll() is None:
        child.kill()
        child.wait()


def exchange(work, udid, origin):
    deadline = time.monotonic() + 300

    def remaining():
        seconds = deadline - time.monotonic()
        if seconds <= 0:
            raise TimeoutError('Interop exceeded 300 seconds')
        return seconds

    def wait(read, child, stage):
        while True:
            remaining()
            value = read()
            if value:
                return value
            if child.poll() is not None:
                raise RuntimeError(f'{stage}: peer exited with status {child.returncode}')
            time.sleep(0.1)

    def container():
        result = subprocess.run(['xcrun', 'simctl', 'get_app_container', udid, 'org.straps.messages', 'data'],
                                capture_output=True, text=True, timeout=remaining())
        if result.returncode == 0:
            path = Path(result.stdout.strip()) / 'Documents'
            if (path / 'ready').exists():
                return path

    client = [work / 'target/debug/straps-message-client', '--state', work / 'editor']
    env = dict(os.environ, SSL_CERT_FILE=str(work / 'root.pem'), NO_PROXY='localhost,127.0.0.1', no_proxy='localhost,127.0.0.1')

    def editor(command, payload=None):
        result = subprocess.run(client + [command], env=env, input=json.dumps(payload) if payload else '',
                                stdout=subprocess.PIPE, text=True, timeout=remaining(), check=True)
        return json.loads(result.stdout)

    tests = subprocess.Popen(['xcodebuild', '-project', 'StrapsMessagesApp.xcodeproj', '-scheme', 'StrapsMessagesApp',
                              '-derivedDataPath', work / 'build', '-destination', f'platform=iOS Simulator,id={udid}',
                              '-parallel-testing-enabled', 'NO', '-only-testing:StrapsMessagesAppTests/LiveInteropTests', 'test'])
    try:
        folder = wait(container, tests, 'XCTest startup')

        def write(name, value):
            temp = folder / (name + '.tmp')
            temp.write_text(value)
            temp.replace(folder / name)

        log = work / 'pair.log'
        with log.open('w') as output:
            pair = subprocess.Popen(client + ['pair', origin, 'Studio'], env=env, text=True, stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, stderr=output)
            try:
                def pairing_code():
                    return re.search(r'Pairing code: ([A-Z0-9-]+)\n', log.read_text(encoding='utf-8', errors='replace'))

                code = wait(pairing_code, pair, 'Rust pairing')
                write('origin', origin)
                write('code', code[1])
                wait(lambda: (folder / 'phone').exists(), tests, 'Swift pairing')
                result, _ = pair.communicate((folder / 'phone').read_text() + '\n', timeout=remaining())
                if pair.returncode or json.loads(result)['status'] != 'initialized':
                    raise RuntimeError('Rust rejected pairing')
            finally:
                stop(pair)
        number = re.search(r'Type this number on the phone: (\d{6})\n', log.read_text())
        if not number:
            raise RuntimeError('Missing Rust confirmation')
        write('confirmation', number[1])
        wait(lambda: (folder / 'paired').exists(), tests, 'Swift confirmation')
        if (folder / 'paired').read_text() != json.loads(result)['pair']:
            raise RuntimeError('Pair IDs differ')
        thread = 'a' * 32
        registration = dict(pid=os.getpid(), instance='b' * 32, sessions=[dict(thread_id=thread, title='Session')], waiting=[])
        if editor('sync', registration)['slot'] != 'sent':
            raise RuntimeError('Rust failed to publish roster')
        sent = editor('send-tracked', {'from': 'Session', 'thread_id': thread, 'text': 'From Rust'})
        write('message', sent['id'])
        wait(lambda: (folder / 'submitted').exists(), tests, 'Swift reply')
        records = editor('receive')
        if len(records) != 1 or records[0]['text'] != 'From Swift' or records[0]['reply_to'] != sent['id']:
            raise RuntimeError('Rust received the wrong reply')
        if records[0]['id'] != (folder / 'submitted').read_text():
            raise RuntimeError('Reply IDs differ')
        if records[0]['thread_id'] != thread or records[0].get('from') is not None:
            raise RuntimeError('Rust expected a v4 reply')
        if any(not latest for route, latest in TestRelay.envelopes):
            raise RuntimeError('Unacknowledged message')
        if tests.wait(timeout=remaining()) != 0:
            raise RuntimeError('LiveInteropTests failed')
        remaining()
    finally:
        stop(tests)


if __name__ == '__main__':
    work = Path(sys.argv[1]).resolve()
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(work / 'server.pem', work / 'server.key')
    with HTTPServer(('127.0.0.1', 0), TestRelay) as server:
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        exchange(work, sys.argv[2], f'https://localhost:{server.server_port}')
    print('Swift and Rust paired, exchanged messages and acknowledged both queues. Swift read the Rust roster.')
