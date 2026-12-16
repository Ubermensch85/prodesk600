#!/usr/bin/env python3
"""Update Transmission default-trackers from newTrackon stable API via RPC."""

import json
import sys
import urllib.error
import urllib.request

TRACKER_URL = "https://newtrackon.com/api/stable"
RPC_URL = "http://127.0.0.1:9091/transmission/rpc"
MIN_TRACKERS = 5
VALID_SCHEMES = ("udp://", "http://", "https://", "ws://", "wss://")


def fetch_trackers(url: str) -> list[str]:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "transmission-tracker-updater/1.0"},
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        if resp.status != 200:
            raise RuntimeError(f"Unexpected HTTP status {resp.status} from {url}")
        raw = resp.read().decode("utf-8", errors="strict")

    seen: set[str] = set()
    trackers: list[str] = []
    for line in raw.splitlines():
        entry = line.strip()
        if not entry or not entry.startswith(VALID_SCHEMES):
            continue
        if entry not in seen:
            seen.add(entry)
            trackers.append(entry)

    if len(trackers) < MIN_TRACKERS:
        raise RuntimeError(
            f"Refusing to update: fetched only {len(trackers)} valid trackers (minimum {MIN_TRACKERS})"
        )
    return trackers


def rpc_call(method: str, arguments: dict, session_id: str = "") -> tuple[dict, str]:
    payload = json.dumps({"method": method, "arguments": arguments}).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if session_id:
        headers["X-Transmission-Session-Id"] = session_id

    req = urllib.request.Request(RPC_URL, data=payload, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8")), session_id
    except urllib.error.HTTPError as exc:
        if exc.code == 409:
            new_sid = exc.headers.get("X-Transmission-Session-Id", "")
            if not new_sid:
                raise RuntimeError("Transmission returned 409 without X-Transmission-Session-Id") from exc
            return rpc_call(method, arguments, new_sid)
        raise


def main() -> int:
    try:
        trackers = fetch_trackers(TRACKER_URL)
        formatted = "\n\n".join(trackers) + "\n"

        current_resp, sid = rpc_call("session-get", {"fields": ["default-trackers"]})
        if current_resp.get("result") != "success":
            raise RuntimeError(f"session-get failed: {current_resp}")

        current_val = current_resp.get("arguments", {}).get("default-trackers", "")
        if current_val.strip() == formatted.strip():
            print(f"Transmission default-trackers already up to date ({len(trackers)} trackers).")
            return 0

        set_resp, _ = rpc_call("session-set", {"default-trackers": formatted}, sid)
        if set_resp.get("result") != "success":
            raise RuntimeError(f"session-set failed: {set_resp}")

        print(f"Updated Transmission default-trackers with {len(trackers)} stable trackers from newTrackon.")
        return 0
    except Exception as exc:
        print(f"Error updating Transmission trackers: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
