#!/usr/bin/env python3
"""Supervisor HTTP server for Manicule's Wolfram host.

Owns networking, bearer authentication, connection/pending-byte bounds, timeouts,
idle shutdown, and spawns a disposable, sandboxed Wolfram worker per /run request.
"""

from __future__ import annotations

import hmac
import json
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import Dict, List, Optional, Tuple


REASON_PHRASES = {
    200: "OK",
    400: "Bad Request",
    401: "Unauthorized",
    404: "Not Found",
    408: "Request Timeout",
    413: "Payload Too Large",
    431: "Request Header Fields Too Large",
    500: "Internal Server Error",
    503: "Service Unavailable",
}

SCRUBBED_ENV_KEYS = ("HOME", "PATH", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME")
MAX_RESULT_BYTES = 20 * 1024 * 1024


def log(*parts: object) -> None:
    stamp = time.strftime("%H:%M:%S")
    print(f"{stamp}  " + "".join(str(p) for p in parts), flush=True)


def env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = int(raw)
        return value if value > 0 else default
    except ValueError:
        return default


def env_float(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
        return value if value > 0 else default
    except ValueError:
        return default


def parse_address(raw: str) -> Tuple[str, int]:
    raw = raw.strip()
    if raw.startswith("["):
        end = raw.find("]")
        if end == -1 or end + 1 >= len(raw) or raw[end + 1] != ":":
            raise ValueError(f"Invalid MANICULE_WOLFRAM_ADDRESS: {raw!r}")
        host = raw[1:end]
        port = int(raw[end + 2 :])
        return host, port
    host, sep, port_str = raw.rpartition(":")
    if not sep or not host:
        raise ValueError(f"Invalid MANICULE_WOLFRAM_ADDRESS: {raw!r}")
    return host, int(port_str)


def parse_worker_override(raw: str) -> Optional[List[str]]:
    raw = raw.strip()
    if not raw:
        return None
    if raw.startswith("["):
        parsed = json.loads(raw)
        if isinstance(parsed, list) and all(isinstance(x, str) for x in parsed) and parsed:
            return parsed
        raise ValueError("MANICULE_WOLFRAM_WORKER_CMD JSON must be a non-empty list of strings")
    return shlex.split(raw)


class PendingBudget:
    """Thread-safe aggregate byte budget across all in-flight HTTP request buffers."""

    def __init__(self, limit: int) -> None:
        self.limit = limit
        self._used = 0
        self._lock = threading.Lock()

    def reserve(self, amount: int) -> bool:
        if amount <= 0:
            return True
        with self._lock:
            if self._used + amount > self.limit:
                return False
            self._used += amount
            return True

    def release(self, amount: int) -> None:
        if amount <= 0:
            return
        with self._lock:
            self._used = max(0, self._used - amount)

    @property
    def used(self) -> int:
        with self._lock:
            return self._used


class RequestReadError(Exception):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.message = message


class ClientDisconnected(Exception):
    pass


def close_cleanly(sock: socket.socket) -> None:
    try:
        sock.setblocking(False)
        try:
            sock.recv(65536)
        except (BlockingIOError, OSError):
            pass
    except OSError:
        pass
    try:
        sock.close()
    except OSError:
        pass


def send_json(sock: socket.socket, status: int, payload: Dict[str, object]) -> None:
    body = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    phrase = REASON_PHRASES.get(status, "Error")
    head = (
        f"HTTP/1.1 {status} {phrase}\r\n"
        f"Content-Type: application/json; charset=utf-8\r\n"
        f"Content-Length: {len(body)}\r\n"
        f"Connection: close\r\n\r\n"
    ).encode("iso-8859-1")
    try:
        sock.settimeout(10.0)
        sock.sendall(head + body)
        try:
            sock.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    except OSError:
        pass


class WolframHostServer:
    def __init__(
        self,
        *,
        token: str,
        host: str,
        port: int,
        host_dir: str,
        idle_minutes: int = 20,
        time_limit: int = 30,
        hard_timeout: Optional[float] = None,
        memory_limit: int = 2_000_000_000,
        max_body: int = 200_000,
        max_header: int = 16_384,
        header_timeout: float = 5.0,
        body_timeout: float = 10.0,
        max_conns: int = 16,
        max_pending_bytes: int = 524_288,
        worker_cmd_override: Optional[List[str]] = None,
    ) -> None:
        self.token = token
        self.expected_auth = f"Bearer {token}".encode("utf-8")
        self.host = host
        self.port = port
        self.host_dir = host_dir
        self.idle_minutes = idle_minutes
        self.time_limit = time_limit
        self.hard_timeout = hard_timeout if hard_timeout is not None else float(time_limit) + 8.0
        self.memory_limit = memory_limit
        self.max_body = max_body
        self.max_header = max_header
        self.header_timeout = header_timeout
        self.body_timeout = body_timeout
        self.max_conns = max_conns
        self.budget = PendingBudget(max_pending_bytes)
        self.worker_cmd_override = worker_cmd_override

        self.conn_sem = threading.BoundedSemaphore(max_conns)
        self.run_lock = threading.Lock()
        self.state_lock = threading.Lock()
        self.stop_event = threading.Event()
        self.last_active = time.monotonic()
        self.active_runs = 0
        self.active_proc: Optional[subprocess.Popen[bytes]] = None
        self.listener: Optional[socket.socket] = None
        self.bound_port: int = port
        self._version: str = "Wolfram Engine"
        self._version_checked = False
        self._version_lock = threading.Lock()

    def start(self) -> None:
        family = socket.AF_INET6 if ":" in self.host else socket.AF_INET
        sock = socket.socket(family, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((self.host, self.port))
        sock.listen(min(max(self.max_conns * 2, 16), 128))
        sock.settimeout(0.5)
        self.listener = sock
        self.bound_port = sock.getsockname()[1]

    def version(self) -> str:
        with self._version_lock:
            if not self._version_checked:
                self._version_checked = True
                if self.worker_cmd_override is None:
                    try:
                        out = subprocess.check_output(
                            ["wolframscript", "-version"],
                            stderr=subprocess.DEVNULL,
                            timeout=3.0,
                        )
                        text = out.decode("utf-8", errors="replace").strip()
                        if text:
                            self._version = text.splitlines()[0].strip()
                    except Exception:
                        pass
            return self._version

    def request_stop(self) -> None:
        self.stop_event.set()
        self._kill_active_proc()
        listener = self.listener
        if listener is not None:
            try:
                listener.close()
            except OSError:
                pass

    def _kill_active_proc(self) -> None:
        with self.state_lock:
            proc = self.active_proc
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                try:
                    proc.kill()
                except OSError:
                    pass

    def serve_forever(self) -> None:
        if self.listener is None:
            self.start()
        assert self.listener is not None
        log(f"Manicule's Wolfram host is listening on {self.host}:{self.bound_port}")

        idle_thread = threading.Thread(target=self._idle_loop, name="idle-watchdog", daemon=True)
        idle_thread.start()

        threads: List[threading.Thread] = []
        try:
            while not self.stop_event.is_set():
                try:
                    client, _ = self.listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break

                if not self.conn_sem.acquire(blocking=False):
                    send_json(client, 503, {"ok": False, "error": "Too many concurrent connections."})
                    close_cleanly(client)
                    continue

                t = threading.Thread(target=self._handle_connection, args=(client,), daemon=True)
                t.start()
                threads = [th for th in threads if th.is_alive()]
                threads.append(t)
        finally:
            self.request_stop()
            for th in threads:
                th.join(timeout=1.0)

    def _idle_loop(self) -> None:
        idle_seconds = 60.0 * self.idle_minutes
        while not self.stop_event.wait(0.5):
            with self.state_lock:
                idle_for = time.monotonic() - self.last_active
                busy = self.active_runs > 0
            if not busy and idle_for >= idle_seconds:
                log(f"No runs for {self.idle_minutes} minutes: stopping.")
                self.request_stop()
                return

    def _handle_connection(self, sock: socket.socket) -> None:
        reserved = 0

        def reserve_more(n: int) -> None:
            nonlocal reserved
            if not self.budget.reserve(n):
                raise RequestReadError(503, "Too many pending requests.")
            reserved += n

        def release_all() -> None:
            nonlocal reserved
            if reserved:
                self.budget.release(reserved)
                reserved = 0

        try:
            method, path, headers, body = self._read_request(sock, reserve_more)
            # Release buffered request bytes before executing worker so long runs don't hold pending budget.
            release_all()

            auth = headers.get("authorization", "").encode("utf-8", errors="replace")
            if not hmac.compare_digest(auth, self.expected_auth):
                log(f"refused {method} {path}: wrong or missing token")
                send_json(sock, 401, {"ok": False, "error": "Wrong or missing token."})
                return

            if method == "GET" and path == "/health":
                send_json(
                    sock,
                    200,
                    {"ok": True, "version": self.version(), "idleMinutes": self.idle_minutes},
                )
            elif method == "POST" and path == "/stop":
                log("Asked to stop.")
                send_json(sock, 200, {"ok": True})
                self.request_stop()
            elif method == "POST" and path == "/run":
                self._handle_run(sock, body)
            else:
                send_json(sock, 404, {"ok": False, "error": "Use POST /run or GET /health."})
        except ClientDisconnected:
            pass
        except RequestReadError as err:
            send_json(sock, err.status, {"ok": False, "error": err.message})
        except Exception as err:
            log(f"unexpected error handling request: {err}")
            send_json(sock, 500, {"ok": False, "error": "Internal server error."})
        finally:
            release_all()
            close_cleanly(sock)
            self.conn_sem.release()

    def _read_request(
        self, sock: socket.socket, reserve_more
    ) -> Tuple[str, str, Dict[str, str], bytes]:
        buf = bytearray()
        header_deadline = time.monotonic() + self.header_timeout

        while True:
            sep = buf.find(b"\r\n\r\n")
            if sep != -1:
                break
            if len(buf) > self.max_header:
                raise RequestReadError(431, "Request headers too large.")
            remaining = header_deadline - time.monotonic()
            if remaining <= 0:
                raise RequestReadError(408, "Request headers timed out.")
            sock.settimeout(remaining)
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                raise RequestReadError(408, "Request headers timed out.")
            except OSError:
                raise ClientDisconnected()
            if not chunk:
                raise ClientDisconnected()
            if len(buf) + len(chunk) > self.max_header:
                raise RequestReadError(431, "Request headers too large.")
            reserve_more(len(chunk))
            buf.extend(chunk)

        header_bytes = bytes(buf[:sep])
        try:
            header_text = header_bytes.decode("iso-8859-1")
        except UnicodeDecodeError:
            raise RequestReadError(400, "Malformed request headers.")

        lines = header_text.split("\r\n")
        request_parts = lines[0].split()
        if len(request_parts) < 2:
            raise RequestReadError(400, "Malformed request line.")
        method, path = request_parts[0], request_parts[1]

        headers: Dict[str, str] = {}
        for line in lines[1:]:
            if not line:
                continue
            if ":" not in line:
                raise RequestReadError(400, "Malformed header line.")
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

        # Authenticate immediately on headers before reading or validating any body.
        auth = headers.get("authorization", "").encode("utf-8", errors="replace")
        if not hmac.compare_digest(auth, self.expected_auth):
            return method, path, headers, b""

        if "chunked" in headers.get("transfer-encoding", "").lower():
            raise RequestReadError(400, "Chunked transfer encoding is not supported.")

        content_length = 0
        if "content-length" in headers:
            raw_len = headers["content-length"]
            if not raw_len.isdigit():
                raise RequestReadError(400, "Invalid Content-Length.")
            content_length = int(raw_len)
            if content_length > self.max_body:
                raise RequestReadError(413, "Too large.")

        body_start = sep + 4
        body_buf = bytearray(buf[body_start:])
        if len(body_buf) > self.max_body:
            raise RequestReadError(413, "Too large.")

        if content_length > len(body_buf):
            body_deadline = time.monotonic() + self.body_timeout
            while len(body_buf) < content_length:
                remaining = body_deadline - time.monotonic()
                if remaining <= 0:
                    raise RequestReadError(408, "Request body timed out.")
                sock.settimeout(remaining)
                to_read = min(16384, content_length - len(body_buf))
                try:
                    chunk = sock.recv(to_read)
                except socket.timeout:
                    raise RequestReadError(408, "Request body timed out.")
                except OSError:
                    raise ClientDisconnected()
                if not chunk:
                    raise ClientDisconnected()
                if len(body_buf) + len(chunk) > self.max_body:
                    raise RequestReadError(413, "Too large.")
                reserve_more(len(chunk))
                body_buf.extend(chunk)

        return method, path, headers, bytes(body_buf[:content_length])

    def _handle_run(self, sock: socket.socket, body_bytes: bytes) -> None:
        try:
            body = json.loads(body_bytes.decode("utf-8"))
        except Exception:
            send_json(sock, 400, {"ok": False, "error": 'Send JSON with the code in "code".'})
            return

        if not isinstance(body, dict):
            send_json(sock, 400, {"ok": False, "error": 'Send JSON with the code in "code".'})
            return

        code = body.get("code")
        if not isinstance(code, str) or not code.strip():
            send_json(sock, 400, {"ok": False, "error": 'Send JSON with the code in "code".'})
            return

        with self.state_lock:
            self.last_active = time.monotonic()
            self.active_runs += 1

        try:
            log("run: ", code.replace("\n", " ")[:120])
            with self.run_lock:
                if self.stop_event.is_set():
                    send_json(sock, 503, {"ok": False, "error": "Host is stopping."})
                    return
                status, answer = self._run_worker(body)
            if answer.get("ok"):
                text = str(answer.get("text", ""))[:120]
                extra = ""
                if "picture" in answer and isinstance(answer["picture"], dict):
                    kb = round((len(answer["picture"].get("light", "")) + len(answer["picture"].get("dark", ""))) / 1024)
                    extra = f" (picture, {kb} KB)"
                elif "model" in answer:
                    extra = " (3D model)"
                log("  -> ", text, extra)
            else:
                log("  x ", answer.get("error", "failed"))
            send_json(sock, status, answer)
        finally:
            with self.state_lock:
                self.last_active = time.monotonic()
                self.active_runs -= 1

    def _build_worker_cmd(self, work_dir: str) -> List[str]:
        if self.worker_cmd_override is not None:
            return list(self.worker_cmd_override)
        home = os.environ.get("HOME", os.path.expanduser("~"))
        sandbox_sb = os.path.join(self.host_dir, "sandbox.sb")
        worker_wl = os.path.join(self.host_dir, "worker.wl")
        return [
            "sandbox-exec",
            "-f",
            sandbox_sb,
            "-D",
            f"HOME={home}",
            "-D",
            f"HOST={self.host_dir}",
            "-D",
            f"WORK_DIR={work_dir}",
            "wolframscript",
            "-file",
            worker_wl,
        ]

    def _run_worker(self, body: Dict[str, object]) -> Tuple[int, Dict[str, object]]:
        work_dir = tempfile.mkdtemp(prefix="manicule-wolfram-")
        os.chmod(work_dir, 0o700)
        req_path = os.path.join(work_dir, "req.json")
        res_path = os.path.join(work_dir, "res.json")

        payload = {"code": body["code"]}
        if "style" in body:
            payload["style"] = body["style"]
        if isinstance(body.get("assumptions"), list):
            payload["assumptions"] = body["assumptions"]
        with open(req_path, "w", encoding="utf-8") as f:
            json.dump(payload, f, separators=(",", ":"), ensure_ascii=False)
        os.chmod(req_path, 0o600)

        child_env: Dict[str, str] = {}
        for key in SCRUBBED_ENV_KEYS:
            if key in os.environ:
                child_env[key] = os.environ[key]
        child_env["MANICULE_WOLFRAM_REQ"] = req_path
        child_env["MANICULE_WOLFRAM_RES"] = res_path
        child_env["MANICULE_WOLFRAM_TIME_LIMIT"] = str(self.time_limit)
        child_env["MANICULE_WOLFRAM_MEMORY_LIMIT"] = str(self.memory_limit)

        cmd = self._build_worker_cmd(work_dir)
        proc: Optional[subprocess.Popen[bytes]] = None
        try:
            proc = subprocess.Popen(
                cmd,
                env=child_env,
                cwd=work_dir,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            with self.state_lock:
                self.active_proc = proc

            try:
                _stdout, stderr = proc.communicate(timeout=self.hard_timeout)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    proc.kill()
                try:
                    proc.communicate(timeout=2.0)
                except Exception:
                    pass
                return 200, {
                    "ok": False,
                    "error": f"It ran past {self.time_limit} seconds and was stopped.",
                    "messages": [],
                }

            if not os.path.exists(res_path):
                err_excerpt = stderr.decode("utf-8", errors="replace").strip()[:300]
                if err_excerpt:
                    log("  worker stderr: ", err_excerpt)
                return 500, {
                    "ok": False,
                    "error": "The Wolfram worker stopped unexpectedly.",
                    "messages": [],
                }

            if os.path.getsize(res_path) > MAX_RESULT_BYTES:
                return 200, {
                    "ok": False,
                    "error": "The result is too large to send.",
                    "messages": [],
                }

            with open(res_path, "rb") as f:
                raw_res = f.read()
            answer = json.loads(raw_res.decode("utf-8"))
            if not isinstance(answer, dict) or not isinstance(answer.get("ok"), bool):
                return 500, {
                    "ok": False,
                    "error": "The Wolfram worker gave an invalid response.",
                    "messages": [],
                }
            return 200, answer
        except Exception as err:
            log(f"  worker error: {err}")
            return 500, {
                "ok": False,
                "error": "The Wolfram worker stopped unexpectedly.",
                "messages": [],
            }
        finally:
            with self.state_lock:
                if self.active_proc is proc:
                    self.active_proc = None
            shutil.rmtree(work_dir, ignore_errors=True)


def main() -> int:
    token = os.environ.get("MANICULE_WOLFRAM_TOKEN", "")
    address = os.environ.get("MANICULE_WOLFRAM_ADDRESS", "")
    if len(token) < 16 or not address:
        print(
            "MANICULE_WOLFRAM_TOKEN and MANICULE_WOLFRAM_ADDRESS must be set; start the host with start.sh.",
            flush=True,
        )
        return 1

    try:
        host, port = parse_address(address)
        worker_override = parse_worker_override(os.environ.get("MANICULE_WOLFRAM_WORKER_CMD", ""))
    except ValueError as err:
        print(str(err), file=sys.stderr, flush=True)
        return 1

    host_dir = os.environ.get("MANICULE_WOLFRAM_HOST_DIR") or os.path.dirname(os.path.abspath(__file__))
    time_limit = env_int("MANICULE_WOLFRAM_TIME_LIMIT", 30)
    server = WolframHostServer(
        token=token,
        host=host,
        port=port,
        host_dir=host_dir,
        idle_minutes=env_int("MANICULE_WOLFRAM_IDLE_MINUTES", 20),
        time_limit=time_limit,
        hard_timeout=env_float("MANICULE_WOLFRAM_HARD_TIMEOUT", float(time_limit) + 8.0),
        memory_limit=env_int("MANICULE_WOLFRAM_MEMORY_LIMIT", 2_000_000_000),
        max_body=env_int("MANICULE_WOLFRAM_MAX_BODY", 200_000),
        max_header=env_int("MANICULE_WOLFRAM_MAX_HEADER", 16_384),
        header_timeout=env_float("MANICULE_WOLFRAM_HEADER_TIMEOUT", 5.0),
        body_timeout=env_float("MANICULE_WOLFRAM_BODY_TIMEOUT", 10.0),
        max_conns=env_int("MANICULE_WOLFRAM_MAX_CONNS", 16),
        max_pending_bytes=env_int("MANICULE_WOLFRAM_MAX_PENDING_BYTES", 524_288),
        worker_cmd_override=worker_override,
    )

    def handle_signal(_signum: int, _frame: object) -> None:
        server.request_stop()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    try:
        server.start()
    except OSError as err:
        log(f"Couldn't listen on {address}: {err}")
        return 1

    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
