#!/usr/bin/env python3
"""
drift — sets the simulated location on a paired iPhone, the same way Xcode's
own "simulate location" does, over Apple's developer channel.

Owns two child processes:
  * the RemoteXPC tunnel  (pymobiledevice3 remote start-tunnel --native)
  * a simulate-location session, which must stay alive for the fix to hold

Exposes a small HTTP API the phone talks to over the LAN.
"""
import json
import os
import queue
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import asynccontextmanager
from typing import Optional, Tuple

import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field

PMD = "pymobiledevice3"
PORT = int(os.environ.get("DRIFT_PORT", "8765"))
ENV = {**os.environ, "PYTHONWARNINGS": "ignore", "PYTHONUNBUFFERED": "1"}
RSD_LINE = re.compile(r"^(\S+)\s+(\d+)$")
LOCK = threading.Lock()


def lan_ip() -> str:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"
    finally:
        s.close()


def discover_device() -> Tuple[str, str]:
    """Return (udid, name) of a paired, reachable device."""
    path = tempfile.mktemp(suffix=".json")
    try:
        subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", path],
                       capture_output=True, text=True, timeout=90)
        data = json.load(open(path))
    finally:
        if os.path.exists(path):
            os.unlink(path)

    for d in data.get("result", {}).get("devices", []):
        conn = d.get("connectionProperties", {})
        hw = d.get("hardwareProperties", {})
        name = d.get("deviceProperties", {}).get("name", "?")
        if conn.get("pairingState") == "paired" and conn.get("transportType"):
            return hw["udid"], name
    raise RuntimeError("no paired device found — open Xcode > Devices and check it is connected")


class Tunnel:
    """The RemoteXPC tunnel. Its RSD host/port change on every start."""

    def __init__(self, udid: str):
        self.udid = udid
        self.proc: Optional[subprocess.Popen] = None
        self.host: Optional[str] = None
        self.port: Optional[int] = None

    @property
    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def start(self, timeout: float = 90.0) -> None:
        self.stop()
        self.proc = subprocess.Popen(
            [PMD, "remote", "start-tunnel", "--native", "--udid", self.udid, "--script-mode"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=ENV)

        q: "queue.Queue[str]" = queue.Queue()
        threading.Thread(target=lambda: [q.put(l) for l in self.proc.stdout], daemon=True).start()

        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError("tunnel process exited; is the device awake and on the same network?")
            try:
                line = q.get(timeout=1.0).strip()
            except queue.Empty:
                continue
            m = RSD_LINE.match(line)
            if m:
                self.host, self.port = m.group(1), int(m.group(2))
                return
        self.stop()
        raise RuntimeError("timed out waiting for the tunnel to come up")

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.proc, self.host, self.port = None, None, None


class Locator:
    """A simulate-location session. The fix holds only while it runs."""

    def __init__(self):
        self.proc: Optional[subprocess.Popen] = None
        self.coord: Optional[Tuple[float, float]] = None   # what we want to hold
        self.restarts = 0
        self.last_error: Optional[str] = None

    @property
    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def set(self, tunnel: Tunnel, lat: float, lon: float) -> None:
        self.stop()
        self.proc = subprocess.Popen(
            [PMD, "developer", "dvt", "simulate-location", "set",
             "--rsd", tunnel.host, str(tunnel.port), "--", str(lat), str(lon)],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=ENV)
        time.sleep(1.5)
        if self.proc.poll() is not None:
            err = (self.proc.stdout.read() or "").strip()
            self.proc = None
            self.last_error = err[-500:] or "simulate-location exited immediately"
            raise RuntimeError(self.last_error)
        self.coord = (lat, lon)
        self.last_error = None

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.proc = None

    def clear(self, tunnel: Tunnel) -> None:
        # Terminating the `set` child already reverts the device to its real
        # location. The `clear` subcommand holds its own session open the same
        # way `set` does, so we fire it, give it a moment to land, and reap it
        # rather than waiting for an exit that never comes.
        self.stop()
        self.coord = None
        self.last_error = None
        proc = subprocess.Popen(
            [PMD, "developer", "dvt", "simulate-location", "clear",
             "--rsd", tunnel.host, str(tunnel.port)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV)
        time.sleep(2.5)
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


STATE = {"tunnel": None, "locator": Locator(), "device": ("", ""), "stop": threading.Event()}


def watchdog() -> None:
    """The simulate-location child can die on its own — the tunnel drops, the
    device sleeps, remoted takes the connection back. Whenever that happens and
    we still want a coordinate held, put it back."""
    while not STATE["stop"].wait(3.0):
        loc: Locator = STATE["locator"]
        tun: Tunnel = STATE["tunnel"]
        # Both halves have to be up. The location child happily outlives the
        # tunnel it speaks through, so watching it alone lets the daemon
        # report a fix it is no longer holding.
        if loc.coord is None or (loc.alive and tun.alive):
            continue
        lat, lon = loc.coord
        with LOCK:
            if loc.coord is None or (loc.alive and tun.alive):
                continue
            try:
                if not tun.alive:
                    loc.stop()          # it speaks through the old tunnel
                    tun.start()
                loc.set(tun, lat, lon)
                loc.restarts += 1
                print(f"[drift] respawned location session ({loc.restarts}) at {lat}, {lon}", flush=True)
            except Exception as e:
                loc.coord = (lat, lon)   # keep wanting it; try again next tick
                loc.last_error = str(e)[-500:]
                print(f"[drift] respawn failed: {e}", flush=True)


@asynccontextmanager
async def lifespan(app: FastAPI):
    udid, name = discover_device()
    STATE["device"] = (udid, name)
    print(f"[drift] device: {name}  ({udid})", flush=True)
    tun = Tunnel(udid)
    print("[drift] starting tunnel ...", flush=True)
    tun.start()
    STATE["tunnel"] = tun
    print(f"[drift] tunnel up: {tun.host} {tun.port}", flush=True)
    print(f"[drift] listening on http://{lan_ip()}:{PORT}  <- point the app here", flush=True)
    threading.Thread(target=watchdog, daemon=True).start()
    yield
    STATE["stop"].set()
    STATE["locator"].stop()
    tun.stop()


app = FastAPI(title="drift", lifespan=lifespan)
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])


class Coord(BaseModel):
    lat: float = Field(ge=-90, le=90)
    lon: float = Field(ge=-180, le=180)


def ensure_tunnel() -> Tunnel:
    tun: Tunnel = STATE["tunnel"]
    if not tun.alive:
        tun.start()
    return tun


@app.get("/status")
def status():
    tun: Tunnel = STATE["tunnel"]
    loc: Locator = STATE["locator"]
    return {
        "device": {"name": STATE["device"][1], "udid": STATE["device"][0]},
        "tunnel": {"alive": tun.alive, "host": tun.host, "port": tun.port},
        "active": loc.alive,
        "coord": {"lat": loc.coord[0], "lon": loc.coord[1]} if loc.coord else None,
        "restarts": loc.restarts,
        "last_error": loc.last_error,
    }


@app.post("/location")
def set_location(c: Coord):
    with LOCK:
        try:
            STATE["locator"].set(ensure_tunnel(), c.lat, c.lon)
        except Exception as e:
            raise HTTPException(status_code=502, detail=str(e))
    return {"ok": True, "lat": c.lat, "lon": c.lon}


@app.post("/clear")
def clear():
    with LOCK:
        try:
            STATE["locator"].clear(ensure_tunnel())
        except Exception as e:
            raise HTTPException(status_code=502, detail=str(e))
    return {"ok": True}


def detach() -> None:
    """Leave the launching shell's session for good.

    `nohup` only ignores SIGHUP and `disown` only drops the job from the
    shell's table; neither moves the process out of the session, so when
    that session is torn down — a terminal closing, a tool runner reaping
    its process group — the helper goes with it. It did, repeatedly, and
    left no trace in the log because it was killed rather than crashing.
    Two forks and a setsid put it somewhere nothing else will sweep.
    """
    if os.fork() > 0:
        os._exit(0)
    os.setsid()
    if os.fork() > 0:
        os._exit(0)


if __name__ == "__main__":
    if "--detach" in sys.argv:
        detach()
    uvicorn.run(app, host="0.0.0.0", port=PORT, log_level="warning")
