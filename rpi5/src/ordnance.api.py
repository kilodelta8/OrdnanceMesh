#!/usr/bin/env python3
## @file ordnance.api.py
## @brief OrdnanceMesh relay API: REST on :8081 plus a live WebSocket stream on :8082.
## @details Runs on the OrdnanceBox (RPi 5). The phone/laptop client prefers the
##          WebSocket (`ws://<relay>:8082/api/v1/stream`) for instant chat, status
##          and CoT beacon events, and falls back to polling the REST endpoints if
##          the upgrade fails. The WebSocket server is hand-rolled on the stdlib
##          (RFC 6455, text frames only) on purpose: the relay image stays
##          dependency-free, so `pip` on a field box with no WAN is never needed.
##
##          REST endpoints (unchanged from v0.1):
##            GET  /api/v1/status    live thermal, WAN and dual-radio health
##            POST /api/v1/beacon    inject PLI / PIN CoT 2.0 XML into OpenTAKServer
##            GET  /api/v1/messages  recent unified [MT] / [MC] / [APP] messages
##            POST /api/v1/messages  store LAN message, forward to AMMB if present
##
##          WebSocket events (JSON `{"type": ..., "data": {...}}`):
##            chat    -> a message entry (same shape as /api/v1/messages items)
##            status  -> the /api/v1/status payload, pushed every STATUS_PUSH_SECONDS
##            beacon  -> a PLI/PIN that was successfully injected into OTS
## @author OrdnanceMesh Project
## @license Apache-2.0

import base64
import collections
import datetime
import hashlib
import json
import logging
import os
import re
import socket
import struct
import subprocess
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [ordnance-api] %(levelname)s: %(message)s",
)
log = logging.getLogger("ordnance-api")

## Bind address for both servers. 0.0.0.0 so the Wi-Fi AP and wired LAN both reach us.
BIND_HOST = os.environ.get("ORDNANCE_API_HOST", "0.0.0.0")
## REST port. Clients derive the WebSocket port as REST + 1.
BIND_PORT = int(os.environ.get("ORDNANCE_API_PORT", "8081"))
## WebSocket port (companion to REST).
WS_PORT = int(os.environ.get("ORDNANCE_WS_PORT", str(BIND_PORT + 1)))
OTS_HOST = os.environ.get("OTS_COT_HOST", "127.0.0.1")
OTS_PORT = int(os.environ.get("OTS_COT_PORT", "8088"))
STALE_MINUTES = int(os.environ.get("COT_STALE_MINUTES", "15"))
AMMB_SEND_URL = os.environ.get("AMMB_SEND_URL", "http://127.0.0.1:8080/api/send")
## How often we push a status event. 5 s keeps the dashboard lively without
## waking `systemctl` (one fork per bridge unit) more than the old 5 s poll did.
STATUS_PUSH_SECONDS = int(os.environ.get("ORDNANCE_STATUS_PUSH", "5"))

## RFC 6455 magic GUID appended to the client key during the handshake.
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
WS_PATH = "/api/v1/stream"

## Ring buffer of recent messages (200 is plenty for a late-joining phone).
MESSAGES = collections.deque(maxlen=200)
MSG_LOCK = threading.Lock()
MSG_SEQ = 0

## Connected WebSocket clients and the lock guarding the set.
WS_CLIENTS = set()
WS_LOCK = threading.Lock()


def utc_iso() -> str:
    """@brief Current UTC time as a full ISO-8601 string.
    @return e.g. `2026-12-12T15:04:05Z`. The old API sent only HH:MM:SSZ, which
            made persisted history ambiguous across midnight."""
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --------------------------------------------------------------------------
# WebSocket plumbing
# --------------------------------------------------------------------------

def ws_encode(text: str, opcode: int = 0x1) -> bytes:
    """@brief Build one unmasked server-to-client WebSocket frame.
    @param text Payload (UTF-8 encoded for text frames).
    @param opcode 0x1 text, 0x8 close, 0xA pong.
    @return Frame bytes. Servers must not mask, per the RFC."""
    payload = text.encode("utf-8")
    n = len(payload)
    head = bytes([0x80 | opcode])
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + struct.pack(">H", n)
    else:
        head += bytes([127]) + struct.pack(">Q", n)
    return head + payload


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    """@brief Read exactly n bytes or raise.
    @param sock Connected socket.
    @param n Byte count.
    @return The bytes.
    @throws ConnectionError if the peer closes mid-read."""
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("peer closed")
        buf += chunk
    return buf


def ws_read_frame(sock: socket.socket):
    """@brief Read one client frame.
    @param sock Connected socket.
    @return Tuple (opcode, payload bytes).
    @throws ConnectionError on close or oversized frame.
    @note Clients only ever send small control frames or nothing at all, so we
          refuse anything above 64 KiB instead of buffering attacker-sized data."""
    b1, b2 = _recv_exact(sock, 2)
    opcode = b1 & 0x0F
    masked = b2 & 0x80
    n = b2 & 0x7F
    if n == 126:
        n = struct.unpack(">H", _recv_exact(sock, 2))[0]
    elif n == 127:
        n = struct.unpack(">Q", _recv_exact(sock, 8))[0]
    if n > 65536:
        raise ConnectionError("frame too large")
    mask = _recv_exact(sock, 4) if masked else b""
    data = _recv_exact(sock, n) if n else b""
    if masked:
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    return opcode, data


class WsClient:
    """@brief One connected WebSocket peer with a send lock.
    @details Broadcasts come from several threads (HTTP handlers, the status
             pusher), so writes to the same socket must be serialised."""

    def __init__(self, sock: socket.socket):
        self.sock = sock
        self.lock = threading.Lock()

    def send(self, frame: bytes) -> bool:
        """@brief Send raw frame bytes.
        @param frame Pre-encoded frame.
        @return False if the peer is gone."""
        try:
            with self.lock:
                self.sock.sendall(frame)
            return True
        except OSError:
            return False


def broadcast(event_type: str, data: dict) -> None:
    """@brief Push an event to every connected WebSocket client.
    @param event_type `chat`, `status` or `beacon`.
    @param data JSON-serialisable body.
    @note Dead clients are pruned here, so no separate reaper thread is needed."""
    frame = ws_encode(json.dumps({"type": event_type, "data": data}))
    with WS_LOCK:
        clients = list(WS_CLIENTS)
    for c in clients:
        if not c.send(frame):
            with WS_LOCK:
                WS_CLIENTS.discard(c)


def handle_ws_connection(sock: socket.socket, addr) -> None:
    """@brief Serve one WebSocket client: handshake, hello snapshot, control frames.
    @param sock Accepted TCP socket.
    @param addr Peer address (for logging)."""
    client = WsClient(sock)
    try:
        sock.settimeout(10)  # a slow-loris peer must not pin a thread forever
        request = b""
        while b"\r\n\r\n" not in request and len(request) < 8192:
            chunk = sock.recv(1024)
            if not chunk:
                return
            request += chunk
        text = request.decode("latin-1")
        lines = text.split("\r\n")
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        path = lines[0].split(" ")[1] if len(lines[0].split(" ")) > 1 else ""
        key = headers.get("sec-websocket-key")
        if path.split("?")[0] != WS_PATH or "websocket" not in headers.get("upgrade", "").lower() or not key:
            sock.sendall(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            return
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        sock.sendall(
            (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode()
        )
        sock.settimeout(None)
        with WS_LOCK:
            WS_CLIENTS.add(client)
        log.info("WS client connected: %s", addr[0])
        # Hello snapshot so the UI isn't blank until the next status tick.
        client.send(ws_encode(json.dumps({"type": "status", "data": status_payload()})))
        with MSG_LOCK:
            backlog = list(MESSAGES)
        for m in backlog:
            client.send(ws_encode(json.dumps({"type": "chat", "data": m})))
        while True:
            opcode, data = ws_read_frame(sock)
            if opcode == 0x8:
                client.send(ws_encode("", 0x8))
                return
            if opcode == 0x9:
                client.send(ws_encode(data.decode("utf-8", "ignore"), 0xA))
    except (OSError, ConnectionError, ValueError):
        pass
    finally:
        with WS_LOCK:
            WS_CLIENTS.discard(client)
        try:
            sock.close()
        except OSError:
            pass


def ws_server() -> None:
    """@brief Accept loop for the WebSocket port (one daemon thread per client)."""
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((BIND_HOST, WS_PORT))
    srv.listen(16)
    log.info("OrdnanceMesh WebSocket stream listening on %s:%s%s", BIND_HOST, WS_PORT, WS_PATH)
    while True:
        conn, addr = srv.accept()
        threading.Thread(target=handle_ws_connection, args=(conn, addr), daemon=True).start()


def status_pusher() -> None:
    """@brief Periodically broadcast relay health to WebSocket clients."""
    while True:
        time.sleep(STATUS_PUSH_SECONDS)
        with WS_LOCK:
            has_clients = bool(WS_CLIENTS)
        if has_clients:  # no listeners, no systemctl forks
            broadcast("status", status_payload())


# --------------------------------------------------------------------------
# Messages and relay helpers
# --------------------------------------------------------------------------

def append_message(net: str, sender: str, text: str) -> dict:
    """@brief Store a message and push it to live clients.
    @param net Network tag (`MT`, `MC`, `APP`).
    @param sender Callsign / label (truncated to 24 chars).
    @param text Body (truncated to 240 chars to fit LoRa payloads).
    @return The stored entry."""
    global MSG_SEQ
    with MSG_LOCK:
        MSG_SEQ += 1
        entry = {
            "id": MSG_SEQ,
            "ts": utc_iso(),
            "net": net,
            "sender": sender[:24],
            "text": text[:240],
        }
        MESSAGES.append(entry)
    broadcast("chat", entry)
    return entry


def tail_bridge_messages():
    """@brief Mirror bridged Meshtastic/MeshCore text from journald into MESSAGES.
    @note Heuristic text matching: the AMMB bridge has no structured feed yet."""
    cmd = ["journalctl", "-u", "ordnance-bridge.service", "-f", "-n", "30", "-o", "cat"]
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        assert proc.stdout is not None
        for raw in proc.stdout:
            line = raw.strip()
            if not line:
                continue
            low = line.lower()
            if "meshtastic" in low and ("rx" in low or "msg" in low or "text" in low):
                append_message("MT", "Meshtastic", line)
            elif "meshcore" in low and ("rx" in low or "msg" in low or "text" in low):
                append_message("MC", "MeshCore", line)
    except OSError as exc:
        log.warning("journalctl bridge tail unavailable: %s", exc)


def forward_to_ammb(sender: str, text: str) -> bool:
    """@brief Forward an app message to the AMMB local API so it reaches RF.
    @param sender Callsign.
    @param text Message body.
    @return True on a 2xx reply. 3 s timeout: AMMB is local, so slower means dead."""
    payload = json.dumps({"sender": sender, "text": f"[{sender}] {text}"}).encode("utf-8")
    req = urllib.request.Request(
        AMMB_SEND_URL,
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            return 200 <= resp.status < 300
    except (OSError, urllib.error.URLError):
        return False


def read_cpu_temp() -> float:
    """@brief SoC temperature in degrees C, or -1.0 if the sensor is unreadable."""
    try:
        with open("/sys/class/thermal/thermal_zone0/temp", "r", encoding="utf-8") as f:
            return round(int(f.read().strip()) / 1000.0, 1)
    except OSError:
        return -1.0


def read_throttled() -> str:
    """@brief Raspberry Pi under-voltage/throttle bitmask as hex (via vcgencmd)."""
    try:
        out = subprocess.check_output(["vcgencmd", "get_throttled"], text=True, timeout=2).strip()
        return out.split("=", 1)[-1] if "=" in out else out
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def read_wan_state() -> str:
    """@brief WAN state written by ordnance-wan-monitor (ONLINE/OFFLINE/UNKNOWN)."""
    try:
        with open("/run/ordnance-wan.state", "r", encoding="utf-8") as f:
            return f.read().strip() or "UNKNOWN"
    except OSError:
        return "UNKNOWN"


def service_active(unit: str) -> bool:
    """@brief Whether a systemd unit is active.
    @param unit Unit name, e.g. `ordnance-bridge.service`."""
    try:
        return subprocess.run(["systemctl", "is-active", "--quiet", unit], timeout=2).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def status_payload() -> dict:
    """@brief Assemble the status JSON shared by REST and the WebSocket.
    @return Status dictionary."""
    return {
        "timestamp_utc": utc_iso(),
        "cpu_temp_c": read_cpu_temp(),
        "throttled_hex": read_throttled(),
        "wan_state": read_wan_state(),
        "bridge_active": service_active("ordnance-bridge.service"),
        "cot_bridge_active": service_active("ordnance-cot-bridge.service"),
        "meshtastic_usb": os.path.exists("/dev/ordnance-meshtastic"),
        "meshcore_usb": os.path.exists("/dev/ordnance-meshcore"),
    }


def build_cot_xml(b_type: str, callsign: str, lat: float, lon: float, alt: float, cot_type: str) -> str:
    """@brief Build a CoT 2.0 event for a PLI or PIN.
    @param b_type `PLI` or `PIN`.
    @param callsign Label shown in ATAK.
    @param lat Latitude degrees.
    @param lon Longitude degrees.
    @param alt Altitude metres HAE.
    @param cot_type CoT type string, e.g. `a-f-G-U-C`.
    @return XML string. The uid is stable per type+callsign so ATAK updates in place
            instead of stacking duplicate icons."""
    now = datetime.datetime.now(datetime.timezone.utc)
    stale = now + datetime.timedelta(minutes=STALE_MINUTES)
    fmt = "%Y-%m-%dT%H:%M:%S.%fZ"
    t_now, t_stale = now.strftime(fmt), stale.strftime(fmt)
    uid = escape(f"ORD-APP-{b_type}-{callsign}")
    return (
        f'<event version="2.0" uid="{uid}" type="{escape(cot_type)}" '
        f'time="{t_now}" start="{t_now}" stale="{t_stale}" how="m-g">'
        f'<point lat="{lat:.6f}" lon="{lon:.6f}" hae="{alt:.1f}" ce="15.0" le="15.0"/>'
        f'<detail><contact callsign="{escape(callsign)}"/>'
        f'<remarks>Sent via OrdnanceMesh Mobile App</remarks></detail>'
        f'</event>\n'
    )


def send_cot(xml_payload: str) -> tuple[bool, str]:
    """@brief Push CoT XML to OpenTAKServer's TCP input.
    @param xml_payload Event XML.
    @return (ok, detail). 4 s connect timeout so a dead OTS can't hang a request thread."""
    try:
        with socket.create_connection((OTS_HOST, OTS_PORT), timeout=4) as sock:
            sock.sendall(xml_payload.encode("utf-8"))
        return True, "ok"
    except OSError as exc:
        return False, str(exc)


class OrdnanceAPIHandler(BaseHTTPRequestHandler):
    """@brief REST handler for status, messages and beacons."""

    def log_message(self, fmt, *args):
        log.info("%s - %s", self.address_string(), fmt % args)

    def _send_json(self, code: int, payload):
        """@brief Send a JSON reply with permissive CORS (LAN-only service)."""
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        self._send_json(204, {})

    def do_GET(self):
        if self.path == "/api/v1/status":
            self._send_json(200, status_payload())
        elif self.path == "/api/v1/messages":
            with MSG_LOCK:
                self._send_json(200, {"messages": list(MESSAGES)})
        else:
            self._send_json(404, {"error": "not_found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0 or length > 4096:
            self._send_json(400, {"error": "invalid_payload_size"})
            return

        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, json.JSONDecodeError) as exc:
            self._send_json(400, {"error": f"bad_json: {exc}"})
            return

        if self.path == "/api/v1/messages":
            sender = re.sub(r"[^A-Za-z0-9_-]", "", str(data.get("sender", "OPS")))[:24] or "OPS"
            text = str(data.get("text", "")).strip()[:240]
            if not text:
                self._send_json(400, {"error": "empty_text"})
                return
            entry = append_message("APP", sender, text)
            forwarded = forward_to_ammb(sender, text)
            self._send_json(200, {"status": "ok", "forwarded_to_rf": forwarded, "message": entry})
            return

        if self.path == "/api/v1/beacon":
            try:
                b_type = str(data.get("type", "PLI")).upper()
                callsign = str(data.get("callsign", "")).strip()[:24]
                lat, lon = float(data["lat"]), float(data["lon"])
                alt = float(data.get("alt", 0.0))
            except (KeyError, TypeError, ValueError) as exc:
                self._send_json(400, {"error": f"bad_request: {exc}"})
                return

            if b_type not in ("PLI", "PIN") or not callsign or not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
                self._send_json(400, {"error": "invalid_beacon_fields"})
                return

            default_cot = "a-f-G-U-C" if b_type == "PLI" else "b-m-p-s-m"
            cot_type = str(data.get("cot_type") or default_cot)[:24]
            ok, msg = send_cot(build_cot_xml(b_type, callsign, lat, lon, alt, cot_type))
            if ok:
                broadcast(
                    "beacon",
                    {"type": b_type, "callsign": callsign, "lat": lat, "lon": lon, "alt": alt, "ts": utc_iso()},
                )
                self._send_json(200, {"status": "injected", "type": b_type, "callsign": callsign})
            else:
                self._send_json(502, {"error": "ots_unreachable", "detail": msg})
            return

        self._send_json(404, {"error": "not_found"})


def main():
    """@brief Start background workers, the WebSocket server and the REST server."""
    threading.Thread(target=tail_bridge_messages, daemon=True).start()
    threading.Thread(target=ws_server, daemon=True).start()
    threading.Thread(target=status_pusher, daemon=True).start()
    server = ThreadingHTTPServer((BIND_HOST, BIND_PORT), OrdnanceAPIHandler)
    log.info("OrdnanceMesh Relay API listening on %s:%s", BIND_HOST, BIND_PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
