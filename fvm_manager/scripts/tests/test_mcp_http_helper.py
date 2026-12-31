import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

SKILL = Path(__file__).resolve().parents[2] / 'codex_skills/flutter-manager-mcp'
HELPER = SKILL / 'scripts/call_flutter_manager.py'
CATALOG = json.loads((SKILL / 'references/tools.json').read_text(encoding='utf-8'))


class McpHelperTest(unittest.TestCase):
    def setUp(self):
        self.requests = []
        self.version = 3
        self.terminal = 'success'
        fixture = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                fixture.requests.append((self.path, body, self.headers.get('Authorization')))
                if self.path == '/tools/get_capabilities':
                    result = {'ok': True, 'apiVersion': fixture.version, 'commands': list(CATALOG)}
                elif self.path == '/tools/get_operation':
                    result = {'ok': True, 'operationId': 'mcp-1', 'status': fixture.terminal}
                elif self.path == '/tools/get_log_history':
                    result = {'ok': False, 'error': 'rejected'}
                else:
                    result = {'ok': True, 'accepted': True, 'operationId': 'mcp-1', 'status': 'running'}
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(result).encode())

            def log_message(self, *_):
                pass

        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        self.port = server.server_port
        worker = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)

    def call(self, *args):
        return subprocess.run(
            [sys.executable, str(HELPER), *args], timeout=10, capture_output=True, text=True,
            env={**os.environ, 'FLUTTER_MANAGER_HOST': '127.0.0.1', 'FLUTTER_MANAGER_PORT': str(self.port),
                 'FLUTTER_MANAGER_TOKEN': 'example-test-token'})

    def test_offline_catalog_and_description(self):
        result = self.call('--list-tools')
        self.assertEqual(result.stdout.splitlines(), list(CATALOG))
        result = self.call('--describe', 'flutter_manager_query_store_versions')
        self.assertEqual(json.loads(result.stdout), CATALOG['query_store_versions'])
        self.assertEqual(self.requests, [])

    def test_json_arguments_and_authenticated_polling(self):
        result = self.call('flutter_manager_build', '--project', '/demo', '--args-json',
                           '{"mode":"release","flavors":["prod"]}', '--wait')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['status'], 'success')
        self.assertEqual([r[0] for r in self.requests],
                         ['/tools/get_capabilities', '/tools/build', '/tools/get_operation'])
        self.assertEqual(self.requests[1][1], {'projectPath': '/demo', 'mode': 'release', 'flavors': ['prod']})
        self.assertEqual(self.requests[2][1], {'operationId': 'mcp-1'})
        self.assertTrue(all(r[2] == 'Bearer example-test-token' for r in self.requests))
        self.assertNotIn('example-test-token', result.stdout + result.stderr)

    def test_file_and_falsy_parameters(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'args.json'
            path.write_text(json.dumps({'projectPath': '/中文项目'}), encoding='utf-8')
            result = self.call('read_console', '--args-file', str(path), '--tail', '0', '--tab-id', 'demo')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.requests[-1][1], {'projectPath': '/中文项目', 'tabId': 'demo', 'tailChars': 0})
        result = self.call('run', '--device-id', 'phone', '--run-mode', 'debug', '--no-open-console')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.requests[-1][1], {'deviceId': 'phone', 'runMode': 'debug', 'openConsole': False})

    def test_invalid_payloads_never_reach_server(self):
        for name, payload in [
            ('build', '[]'), ('clean', '{}'), ('../other', '{}'),
            ('project_action', '{"action":"clear_build"}'),
            ('configure_project', '{"pgyer":{"apiKey":"new"}}'),
            ('configure_project', '{"bugly":{"enabled":true}}'),
            ('sign_apks', '{"files":[{"filePath":"a.apk","replaceSource":true}]}'),
            ('build', '{"cleanBeforeBuild":true}'), ('list_releases', '{"limit":true}'),
            ('parse_log', '{"filePath":"a.log","limit":1001}'),
            ('get_operation', '{}'), ('get_store_profiles', '{"projectPath":null}'),
        ]:
            with self.subTest(name=name):
                result = self.call(name, '--args-json', payload)
                self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.requests, [])

    def test_old_manager_and_failure_results(self):
        self.version = 2
        self.assertNotEqual(self.call('build').returncode, 0)
        self.assertEqual([r[0] for r in self.requests], ['/tools/get_capabilities'])
        self.version = 3
        self.assertNotEqual(self.call('get_log_history').returncode, 0)
        for status in ('failed', 'cancelled'):
            self.terminal = status
            result = self.call('dependencies', '--project', '/demo', '--wait')
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(json.loads(result.stdout)['status'], status)
        self.assertEqual(len([r for r in self.requests if r[0] == '/tools/dependencies']), 2)


if __name__ == '__main__':
    unittest.main()
