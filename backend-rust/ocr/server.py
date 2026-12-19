#!/usr/bin/env python3
"""Bounded, authenticated HTTP worker, initialized once before accepting work."""

import concurrent.futures
import hmac
import json
import os
import signal
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

from solver import Engine, InputError, MODEL_VERSION

MAX_BODY_BYTES = 1500000


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise InputError("duplicate_json_key")
        result[key] = value
    return result


class BoundedServer(HTTPServer):
    def __init__(self, address, engine, token):
        super().__init__(address, Handler)
        self.engine = engine
        self.token = token
        self.slots = threading.BoundedSemaphore(3)
        self.inference = threading.BoundedSemaphore(1)
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=3)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            try:
                request.sendall(b"HTTP/1.0 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
            finally:
                self.shutdown_request(request)
            return

        def run():
            try:
                request.settimeout(15)
                self.finish_request(request, address)
            except (OSError, ValueError):
                pass
            finally:
                self.shutdown_request(request)
                self.slots.release()
        self.pool.submit(run)

    def server_close(self):
        super().server_close()
        self.pool.shutdown(wait=True, cancel_futures=True)


class Handler(BaseHTTPRequestHandler):
    server_version = "LibseatOCR/1"

    def log_message(self, *args):
        pass

    def authorized(self):
        value = self.headers.get("Authorization", "")
        return hmac.compare_digest(value, "Bearer " + self.server.token)

    def send_json(self, status, data):
        body = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if not self.authorized():
            return self.send_json(401, {"error": "unauthorized"})
        if self.path != "/internal/healthz":
            return self.send_json(404, {"error": "not_found"})
        return self.send_json(200, {"ready": self.server.engine.ready, "model_version": MODEL_VERSION})

    def do_POST(self):
        if not self.authorized():
            return self.send_json(401, {"error": "unauthorized"})
        kinds = {"/internal/v1/solve/login": "login", "/internal/v1/solve/booking": "booking"}
        if self.path not in kinds:
            return self.send_json(404, {"error": "not_found"})
        if self.headers.get("Content-Type", "").split(";", 1)[0] != "application/json":
            return self.send_json(415, {"error": "json_required"})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= MAX_BODY_BYTES:
                return self.send_json(413, {"error": "body_too_large"})
            payload = json.loads(self.rfile.read(size), object_pairs_hook=unique_object)
            fields = {"image_base64", "request_id", "deadline"}
            if kinds[self.path] == "booking":
                fields |= {"hint_image_base64", "required_count"}
            if not isinstance(payload, dict) or set(payload) != fields:
                raise InputError("invalid_fields")
            if not isinstance(payload["request_id"], str) or not 1 <= len(payload["request_id"]) <= 128:
                raise InputError("invalid_request_id")
            if not self.server.inference.acquire(blocking=False):
                return self.send_json(503, {"error": "worker_busy"})
            try:
                result = self.server.engine.solve(kinds[self.path], payload)
            finally:
                self.server.inference.release()
            return self.send_json(200, result)
        except (InputError, json.JSONDecodeError, UnicodeError, ValueError, KeyError) as exc:
            code = str(exc) if isinstance(exc, InputError) else "invalid_request"
            return self.send_json(400, {"error": code})
        except Exception:
            # No exception, image, token, payload or stack trace is logged.
            return self.send_json(503, {"error": "inference_failed"})


def main():
    token = os.environ.get("OCR_INTERNAL_TOKEN", "")
    if len(token) < 32:
        raise SystemExit("OCR_INTERNAL_TOKEN must contain at least 32 characters")
    host = os.environ.get("OCR_LISTEN_HOST", "127.0.0.1")
    port = int(os.environ.get("OCR_LISTEN_PORT", "7791"))
    threads = int(os.environ.get("OCR_MODEL_THREADS", "1"))
    if not 1 <= threads <= 4:
        raise SystemExit("OCR_MODEL_THREADS must be 1–4")
    engine = Engine(threads)
    server = BoundedServer((host, port), engine, token)

    def stop(*args):
        threading.Thread(target=server.shutdown, daemon=True).start()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    print(json.dumps({"component": "ocr", "ready": True, "model_version": MODEL_VERSION}), flush=True)
    try:
        server.serve_forever(poll_interval=0.25)
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
