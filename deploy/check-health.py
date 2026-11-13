#!/usr/bin/python3
"""Check local services without exposing internal authorization tokens."""

import json
import shlex
import sys
import urllib.error
import urllib.request
from pathlib import Path


def token(path, name):
    for line in Path(path).read_text().splitlines():
        key, separator, value = line.partition("=")
        if separator and key.strip() == name:
            values = shlex.split(value, comments=False)
            if len(values) == 1:
                return values[0]
    raise ValueError("missing_internal_token")


def main():
    try:
        ops = token("/etc/libseat/libseat.env", "OPS_TOKEN")
        ocr = token("/etc/libseat/ocr.env", "OCR_INTERNAL_TOKEN")
    except (OSError, ValueError):
        print("Cannot read service configuration; run sudo /opt/libseat/bin/check-health", file=sys.stderr)
        return 1

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    result = {}
    healthy = True
    for name, url, secret in [
        ("api_live", "http://127.0.0.1:7790/health/live", None),
        ("api_ready", "http://127.0.0.1:7790/health/ready", ops),
        ("ocr", "http://127.0.0.1:7791/internal/healthz", ocr),
    ]:
        headers = {} if secret is None else {"Authorization": "Bearer " + secret}
        request = urllib.request.Request(url, headers=headers)
        try:
            try:
                response = opener.open(request, timeout=5)
            except urllib.error.HTTPError as error:
                response = error
            with response:
                body = json.load(response)
                data = body.get("data", {})
                if name == "api_live":
                    ready = body.get("ok") is True and data.get("status") == "alive"
                elif name == "api_ready":
                    ready = body.get("ok") is True and data.get("ready") is True
                else:
                    ready = body.get("ready") is True
                result[name] = {"status": response.status, "ready": ready}
                if name == "api_ready":
                    result[name]["components"] = data.get("components", {})
                if name == "ocr":
                    result[name]["model_version"] = body.get("model_version")
                healthy = healthy and response.status == 200 and ready
        except (OSError, ValueError, TypeError):
            result[name] = {"ready": False}
            healthy = False
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if healthy else 1


if __name__ == "__main__":
    sys.exit(main())
