#!/usr/bin/env python3
"""Integration and static security tests for WolframHost/server.py, worker.wl, and sandbox.sb."""

from __future__ import annotations

import json
import os
import socket
import sys
import tempfile
import threading
import time
import unittest
from typing import Dict, Optional, Tuple

HOST_DIR = os.path.dirname(os.path.abspath(__file__))
if HOST_DIR not in sys.path:
    sys.path.insert(0, HOST_DIR)

import server  # noqa: E402


MOCK_WORKER_SCRIPT = r"""
import json, os, sys, time

req_path = os.environ["MANICULE_WOLFRAM_REQ"]
res_path = os.environ["MANICULE_WOLFRAM_RES"]
with open(req_path, "r", encoding="utf-8") as f:
    req = json.load(f)

code = req["code"]
if code == "SLEEP":
    time.sleep(10)
elif code == "ECHO_REQ":
    answer = {"ok": True, "tex": "", "text": json.dumps(req), "messages": [], "seconds": 0.01}
    with open(res_path, "w", encoding="utf-8") as f:
        json.dump(answer, f)
    sys.exit(0)
elif code == "CRASH":
    sys.stderr.write("simulated crash\n")
    sys.exit(2)
elif code == "INVALID_JSON":
    with open(res_path, "wb") as f:
        f.write(b"{not-json")
    sys.exit(0)
elif code == "ENV_CHECK":
    answer = {
        "ok": True,
        "tex": "",
        "text": json.dumps({
            "pid": os.getpid(),
            "has_token": "MANICULE_WOLFRAM_TOKEN" in os.environ,
            "has_address": "MANICULE_WOLFRAM_ADDRESS" in os.environ,
            "env_keys": sorted(os.environ.keys()),
        }),
        "messages": [],
        "seconds": 0.01,
    }
    with open(res_path, "w", encoding="utf-8") as f:
        json.dump(answer, f)
    sys.exit(0)

answer = {"ok": True, "tex": code, "text": code, "messages": [], "seconds": 0.01}
with open(res_path, "w", encoding="utf-8") as f:
    json.dump(answer, f)
"""


def raw_http_request(
    port: int,
    raw_bytes: bytes,
    timeout: float = 5.0,
) -> Tuple[int, Dict[str, str], bytes]:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall(raw_bytes)
        chunks = []
        while True:
            data = sock.recv(4096)
            if not data:
                break
            chunks.append(data)
    raw = b"".join(chunks)
    head, _, body = raw.partition(b"\r\n\r\n")
    lines = head.decode("iso-8859-1").split("\r\n")
    status = int(lines[0].split()[1])
    headers: Dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return status, headers, body


class WolframHostTests(unittest.TestCase):
    TOKEN = "0123456789abcdef0123456789abcdef"

    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.worker_script = os.path.join(self.tmpdir.name, "mock_worker.py")
        with open(self.worker_script, "w", encoding="utf-8") as f:
            f.write(MOCK_WORKER_SCRIPT)
        self.srv: Optional[server.WolframHostServer] = None
        self.thread: Optional[threading.Thread] = None

    def tearDown(self) -> None:
        if self.srv is not None:
            self.srv.request_stop()
        if self.thread is not None:
            self.thread.join(timeout=3.0)
        self.tmpdir.cleanup()

    def start_server(self, **kwargs) -> int:
        defaults = dict(
            token=self.TOKEN,
            host="127.0.0.1",
            port=0,
            host_dir=HOST_DIR,
            idle_minutes=20,
            time_limit=2,
            hard_timeout=0.6,
            header_timeout=0.35,
            body_timeout=0.35,
            max_body=1024,
            max_header=2048,
            max_conns=4,
            max_pending_bytes=1500,
            worker_cmd_override=[sys.executable, self.worker_script],
        )
        defaults.update(kwargs)
        self.srv = server.WolframHostServer(**defaults)
        self.srv.start()
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()
        return self.srv.bound_port

    def test_auth_rejected_on_headers_before_body(self) -> None:
        port = self.start_server()
        # Send only headers (promising a 500-byte body) with wrong token; must reply 401 immediately without waiting for body.
        with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
            sock.settimeout(1.0)
            req = (
                "POST /run HTTP/1.1\r\n"
                "Host: localhost\r\n"
                "Authorization: Bearer wrongtoken\r\n"
                "Content-Length: 500\r\n\r\n"
            ).encode("ascii")
            sock.sendall(req)
            resp = sock.recv(4096)
        self.assertIn(b"401 Unauthorized", resp)
        self.assertEqual(self.srv.budget.used, 0)

    def test_oversized_content_length_rejected_before_body(self) -> None:
        port = self.start_server(max_body=100)
        with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
            sock.settimeout(1.0)
            req = (
                "POST /run HTTP/1.1\r\n"
                f"Authorization: Bearer {self.TOKEN}\r\n"
                "Content-Length: 99999\r\n\r\n"
            ).encode("ascii")
            sock.sendall(req)
            resp = sock.recv(4096)
        self.assertIn(b"413 Payload Too Large", resp)
        self.assertEqual(self.srv.budget.used, 0)

    def test_fragmented_valid_request_succeeds(self) -> None:
        port = self.start_server()
        payload = json.dumps({"code": "1+1"}).encode("utf-8")
        req = (
            "POST /run HTTP/1.1\r\n"
            f"Authorization: Bearer {self.TOKEN}\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(payload)}\r\n\r\n"
        ).encode("ascii") + payload
        with socket.create_connection(("127.0.0.1", port), timeout=3.0) as sock:
            sock.settimeout(2.0)
            for i in range(0, len(req), 7):
                sock.sendall(req[i : i + 7])
                time.sleep(0.005)
            resp = b""
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                resp += chunk
        _, _, body = resp.partition(b"\r\n\r\n")
        data = json.loads(body.decode("utf-8"))
        self.assertTrue(data["ok"])
        self.assertEqual(data["text"], "1+1")

    def test_incomplete_header_and_body_timeout_and_disconnect_cleanup(self) -> None:
        port = self.start_server(header_timeout=0.2, body_timeout=0.2)

        # Incomplete header times out with 408
        with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
            sock.settimeout(1.5)
            sock.sendall(b"GET /health HTTP/1.1\r\n")
            resp = sock.recv(4096)
        self.assertIn(b"408 Request Timeout", resp)

        # Incomplete body times out with 408
        with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
            sock.settimeout(1.5)
            sock.sendall(
                (
                    "POST /run HTTP/1.1\r\n"
                    f"Authorization: Bearer {self.TOKEN}\r\n"
                    "Content-Length: 50\r\n\r\n"
                    '{"code":'
                ).encode("ascii")
            )
            resp = sock.recv(4096)
        self.assertIn(b"408 Request Timeout", resp)

        # Abrupt disconnect releases budget
        sock = socket.create_connection(("127.0.0.1", port), timeout=2.0)
        sock.sendall(b"POST /run HTTP/1.1\r\nAuthorization: Bearer " + self.TOKEN.encode("ascii"))
        sock.close()
        time.sleep(0.05)
        self.assertEqual(self.srv.budget.used, 0)

    def test_connection_and_pending_byte_caps_and_recovery(self) -> None:
        port = self.start_server(max_conns=2, max_pending_bytes=300, header_timeout=1.5, body_timeout=1.5)

        # Fill both connection slots with slow partial requests (~120 bytes each -> 240 <= 300)
        holders = []
        try:
            for _ in range(2):
                s = socket.create_connection(("127.0.0.1", port), timeout=2.0)
                s.sendall(b"POST /run HTTP/1.1\r\nX-Pad: " + b"a" * 80)
                holders.append(s)
            time.sleep(0.05)

            # Third concurrent connection hits max_conns -> 503
            status, _, _ = raw_http_request(
                port,
                f"GET /health HTTP/1.1\r\nAuthorization: Bearer {self.TOKEN}\r\n\r\n".encode("ascii"),
            )
            self.assertEqual(status, 503)
        finally:
            for s in holders:
                s.close()

        time.sleep(0.1)
        self.assertEqual(self.srv.budget.used, 0)

        # Now test aggregate pending bytes cap with max_conns=4, max_pending_bytes=120
        self.srv.request_stop()
        self.thread.join(timeout=2.0)
        port = self.start_server(max_conns=4, max_pending_bytes=120, header_timeout=1.5, body_timeout=1.5)
        s1 = socket.create_connection(("127.0.0.1", port), timeout=2.0)
        try:
            s1.sendall(b"GET /health HTTP/1.1\r\nX-Pad: " + b"b" * 70)
            time.sleep(0.05)
            status, _, _ = raw_http_request(
                port,
                f"GET /health HTTP/1.1\r\nAuthorization: Bearer {self.TOKEN}\r\n\r\n".encode("ascii"),
            )
            self.assertEqual(status, 503)
        finally:
            s1.close()

        time.sleep(0.1)
        self.assertEqual(self.srv.budget.used, 0)
        status, _, body = raw_http_request(
            port,
            f"GET /health HTTP/1.1\r\nAuthorization: Bearer {self.TOKEN}\r\n\r\n".encode("ascii"),
        )
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body.decode("utf-8"))["ok"])

    def test_worker_env_scrubbed_and_disposable_per_request(self) -> None:
        port = self.start_server()
        payload = json.dumps({"code": "ENV_CHECK"}).encode("utf-8")
        req = (
            "POST /run HTTP/1.1\r\n"
            f"Authorization: Bearer {self.TOKEN}\r\n"
            f"Content-Length: {len(payload)}\r\n\r\n"
        ).encode("ascii") + payload

        s1, _, b1 = raw_http_request(port, req)
        s2, _, b2 = raw_http_request(port, req)
        self.assertEqual(s1, 200)
        self.assertEqual(s2, 200)
        info1 = json.loads(json.loads(b1.decode("utf-8"))["text"])
        info2 = json.loads(json.loads(b2.decode("utf-8"))["text"])
        self.assertFalse(info1["has_token"])
        self.assertFalse(info1["has_address"])
        self.assertNotEqual(info1["pid"], info2["pid"])

    def test_worker_timeout_and_crash_and_health_and_stop(self) -> None:
        port = self.start_server(time_limit=1, hard_timeout=0.35)

        def send_code(code: str) -> Tuple[int, Dict[str, object]]:
            payload = json.dumps({"code": code}).encode("utf-8")
            req = (
                "POST /run HTTP/1.1\r\n"
                f"Authorization: Bearer {self.TOKEN}\r\n"
                f"Content-Length: {len(payload)}\r\n\r\n"
            ).encode("ascii") + payload
            st, _, body = raw_http_request(port, req, timeout=4.0)
            return st, json.loads(body.decode("utf-8"))

        # Start slow request and verify /health still answers promptly while /run is busy
        slow_result = {}

        def run_slow() -> None:
            slow_result["res"] = send_code("SLEEP")

        t = threading.Thread(target=run_slow)
        t.start()
        time.sleep(0.08)
        hst, _, hbody = raw_http_request(
            port,
            f"GET /health HTTP/1.1\r\nAuthorization: Bearer {self.TOKEN}\r\n\r\n".encode("ascii"),
        )
        self.assertEqual(hst, 200)
        self.assertTrue(json.loads(hbody.decode("utf-8"))["ok"])

        t.join(timeout=3.0)
        st, ans = slow_result["res"]
        self.assertEqual(st, 200)
        self.assertFalse(ans["ok"])
        self.assertIn("stopped", str(ans["error"]))

        # Crashed worker -> 500 clean JSON, server survives
        st, ans = send_code("CRASH")
        self.assertEqual(st, 500)
        self.assertFalse(ans["ok"])

        # Subsequent normal request succeeds
        st, ans = send_code("2+2")
        self.assertEqual(st, 200)
        self.assertTrue(ans["ok"])
        self.assertEqual(ans["text"], "2+2")

        # POST /stop shuts down cleanly
        st, _, body = raw_http_request(
            port,
            f"POST /stop HTTP/1.1\r\nAuthorization: Bearer {self.TOKEN}\r\n\r\n".encode("ascii"),
        )
        self.assertEqual(st, 200)
        self.assertTrue(json.loads(body.decode("utf-8"))["ok"])
        self.thread.join(timeout=3.0)
        self.assertFalse(self.thread.is_alive())

    def test_worker_wl_and_sandbox_sb_hardening(self) -> None:
        with open(os.path.join(HOST_DIR, "worker.wl"), "r", encoding="utf-8") as f:
            wl = f.read()
        self.assertIn('Begin["ManiculeHost`"]', wl)
        self.assertIn("forbiddenContexts[", wl)
        self.assertIn("{Protected, Locked}", wl)
        for blocked_sym in ('"$Context"', '"$ContextPath"', '"Unprotect"', '"SetAttributes"', '"Begin"', '"OwnValues"', '"Remove"'):
            self.assertIn(blocked_sym, wl)
        self.assertNotIn("SocketListen", wl.split("$blocked", 1)[1].split(";", 1)[1])

        with open(os.path.join(HOST_DIR, "sandbox.sb"), "r", encoding="utf-8") as f:
            sb = f.read()
        self.assertIn('(allow file-read* file-write* (subpath (param "WORK_DIR")))', sb)
        self.assertIn('(deny network-inbound (local ip "*:*"))', sb)
        self.assertIn('(allow network-inbound (local ip "localhost:*"))', sb)
        self.assertIn('(deny network-bind (local ip "*:*"))', sb)
        self.assertIn('(allow network-bind (local ip "localhost:*"))', sb)

    def test_assumptions_forwarded_and_validated_in_worker(self) -> None:
        port = self.start_server()
        payload = json.dumps({"code": "ECHO_REQ", "assumptions": ["m > 0", "Element[n, Integers]"]}).encode("utf-8")
        req = (
            "POST /run HTTP/1.1\r\n"
            f"Authorization: Bearer {self.TOKEN}\r\n"
            f"Content-Length: {len(payload)}\r\n\r\n"
        ).encode("ascii") + payload
        status, _, body = raw_http_request(port, req)
        self.assertEqual(status, 200)
        res = json.loads(body.decode("utf-8"))
        self.assertTrue(res["ok"])
        forwarded = json.loads(res["text"])
        self.assertEqual(forwarded["assumptions"], ["m > 0", "Element[n, Integers]"])

        with open(os.path.join(HOST_DIR, "worker.wl"), "r", encoding="utf-8") as f:
            wl = f.read()
        self.assertIn("heldAssumps", wl)
        self.assertIn("Block[{$Assumptions = assumpExpr}", wl)
        self.assertIn('"condition"', wl)


if __name__ == "__main__":
    unittest.main()
