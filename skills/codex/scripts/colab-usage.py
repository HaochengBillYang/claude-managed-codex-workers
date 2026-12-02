#!/usr/bin/env python3
"""Read-only Colab quota/CCU query using google-colab-cli's authenticated client."""

import json
import sys
from urllib.parse import urljoin


def is_num(val):
    return isinstance(val, (int, float)) and not isinstance(val, bool)


def is_str_list(val):
    return isinstance(val, list) and all(isinstance(item, str) for item in val)


def parse_ccu_info(arr):
    if not isinstance(arr, list) or len(arr) < 3:
        return {"error": "unexpected ccu-info shape"}
    if not (is_num(arr[0]) and is_num(arr[1]) and isinstance(arr[2], int) and not isinstance(arr[2], bool)):
        return {"error": "unexpected ccu-info shape"}

    out = {
        "paid_units": arr[0],
        "rate_per_h": arr[1],
        "active_sessions": arr[2],
    }

    if len(arr) > 3 and is_str_list(arr[3]):
        out["eligible_gpus"] = arr[3]

    # Fields [5]-[7] are inferred from observed responses; omit on unexpected shapes.
    if len(arr) > 5 and isinstance(arr[5], list) and len(arr[5]) >= 2:
        if is_num(arr[5][0]):
            out["free_quota"] = arr[5][0]
        if is_num(arr[5][1]):
            out["free_refill_at"] = arr[5][1]

    if len(arr) > 6 and is_str_list(arr[6]):
        out["eligible_tpus"] = arr[6]

    return out


def fetch():
    try:
        from colab_cli.common import state
        from colab_cli.client import TUN_ENDPOINT
    except ImportError:
        return {"error": "colab_cli not installed"}

    try:
        c = state.client
        if c is None:
            return {"error": "not signed in"}
        r = c.session.request(
            "GET",
            urljoin(c.colab_domain, f"{TUN_ENDPOINT}/ccu-info"),
            params={"authuser": "0"},
            timeout=20,
        )
    except SystemExit:
        return {"error": "not signed in"}
    except Exception as exc:
        msg = str(exc).lower()
        if any(tok in msg for tok in ("auth", "login", "sign in", "credential", "token")):
            return {"error": "not signed in"}
        return {"error": f"request failed ({type(exc).__name__})"}

    status = getattr(r, "status_code", 200)
    if status in (401, 403):
        return {"error": "not signed in"}
    if status >= 400:
        return {"error": f"http {status}"}

    try:
        raw = c._strip_xssi_prefix(r.text)
        arr = json.loads(raw)
    except Exception:
        return {"error": "invalid response"}

    return parse_ccu_info(arr)


def main():
    try:
        result = fetch()
    except BaseException as exc:
        if isinstance(exc, KeyboardInterrupt):
            raise
        result = {"error": f"failed ({type(exc).__name__})"}
    sys.stdout.write(json.dumps(result) + "\n")


if __name__ == "__main__":
    main()
