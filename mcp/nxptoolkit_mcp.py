#!/usr/bin/env python3
"""NXP Toolkit MCP server.

Thin FastMCP relay over the NXP Toolkit HTTP API (http://127.0.0.1:${NXP_PORT:-17931}).
The app owns the boards list (Flash Boards.json), the Flash Tool settings and the USBDM
runs; this process only makes HTTP calls. Everything shows live in the app's Flash Tool tab.

Typical loops for an assistant:
  Flash a board:   status -> select_board -> (ask the user) -> run_action("program", confirm=True)
  Back up a chip:  run_action("read", out="~/Documents/<name> read-back.s19")
  New product:     list_boards (see devices/targets) -> add_board(...) -> status (green fingerprint?)

Run:       python3 mcp/nxptoolkit_mcp.py
Register:  claude mcp add -s user nxp-toolkit -- python3 "<abs>/mcp/nxptoolkit_mcp.py"
Needs:     mcp>=1.30.0,<2 (FastMCP was removed in mcp 2.x)
"""
from __future__ import annotations

import json
import os
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Annotated, Any, Literal

from mcp.server.fastmcp import FastMCP
from pydantic import Field

PORT = int(os.environ.get("NXP_PORT", "17931"))
BASE = os.environ.get("NXPTOOLKIT_URL", f"http://127.0.0.1:{PORT}")
APP = os.environ.get(
    "NXPTOOLKIT_APP",
    "/Applications/NXP Toolkit.app",
)

mcp = FastMCP(
    "nxp-toolkit",
    instructions=(
        "NXP Toolkit flashes NXP/Freescale HCS08 microcontrollers (validated on the MC9S08AW16) "
        "through a JS16 USBDM pod, and keeps a list of boards (products) that each set up the "
        "Flash Tool in one pick: device, flash map, bus clock, firmware .s19 and its SHA-256. Start with "
        "status. SAFETY: program/program_norun/erase overwrite the chip; say which board and file you "
        "will flash, get the user's OK, then pass confirm=true. Check status first: s19.matchesBoard must "
        "be true (fingerprint) unless the user chose a different file. Leave busHz blank (the engine "
        "measures the bus clock; a wrong value mistimes flash writes). A program takes about 2 minutes. "
        "To keep a copy of what a board ran before, run_action('read', out=...) first. New products: "
        "add_board with name, product part number, board part number, microcontroller and firmware path."
    ),
)


class NXPToolkitError(Exception):
    pass


def _call(method: str, path: str, body: dict | None = None, query: dict | None = None, timeout: float = 30) -> Any:
    url = BASE + path
    if query:
        url += "?" + urllib.parse.urlencode({k: v for k, v in query.items() if v is not None})
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            out = json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            err = json.loads(e.read() or b"{}")
        except Exception:
            err = {"error": str(e)}
        err["status"] = e.code
        raise NXPToolkitError(json.dumps(err))
    except (urllib.error.URLError, ConnectionError, TimeoutError) as e:
        raise NXPToolkitError(json.dumps({
            "error": f"NXP Toolkit not reachable at {BASE} ({e}). Call launch_app, or open the app.",
            "code": "unreachable",
        }))
    if isinstance(out, dict) and out.get("ok") is False:
        raise NXPToolkitError(json.dumps(out))
    return out


def _clean(d: dict) -> dict:
    """Drop arguments the caller left unset so the app keeps its current values."""
    return {k: v for k, v in d.items() if v is not None}


# ---------------------------------------------------------------- app / status

@mcp.tool()
def launch_app() -> dict:
    """Start NXP Toolkit if it isn't running and wait for its API. Returns status.
    The window may open on another monitor."""
    try:
        return _call("GET", "/status", timeout=2)
    except NXPToolkitError:
        subprocess.run(["open", "-a", APP], check=False)
        for _ in range(60):
            time.sleep(0.5)
            try:
                return _call("GET", "/status", timeout=2)
            except NXPToolkitError:
                continue
    return _call("GET", "/status")


@mcp.tool()
def status() -> dict:
    """Selected board, Flash Tool settings, the .s19 (path, exists, sha256, matchesBoard),
    engine/python, and the current or last run (seq, title, running, exit)."""
    return _call("GET", "/status")


@mcp.tool()
def show(tab: Literal["flash", "compiler", "port"] = "flash") -> dict:
    """Bring the NXP Toolkit window to the front on the given tab."""
    return _call("POST", "/show", {"tab": tab})


# ---------------------------------------------------------------- boards

@mcp.tool()
def list_boards() -> dict:
    """Saved boards (products) plus the device presets and BDM targets a board may use."""
    return _call("GET", "/boards")


@mcp.tool()
def add_board(
    name: Annotated[str, Field(description="Product name shown in the drop-down, e.g. 'Oven controller'")],
    product_pn: Annotated[str | None, Field(description="Product part number(s), e.g. '1234-56 / 1234-57'")] = None,
    board_pn: Annotated[str | None, Field(description="Control board part number, e.g. '789-01'")] = None,
    mcu: Annotated[str | None, Field(description="Microcontroller, e.g. 'MC9S08AW16'")] = None,
    firmware: Annotated[str | None, Field(description="Absolute path to the release .s19 ('~' allowed)")] = None,
    sha256: Annotated[str | None, Field(description="Expected SHA-256 of the .s19; computed from the file when omitted")] = None,
    device: Annotated[str | None, Field(description="Device preset key (see list_boards.devices); 'custom' uses the flash map")] = None,
    target: Annotated[Literal["hcs08", "rs08", "hcs12", "cfv1"] | None, Field(description="BDM family; only hcs08 can be programmed")] = None,
    flash_base: Annotated[str | None, Field(description="Flash controller register base, hex (custom device only)")] = None,
    flash_start: Annotated[str | None, Field(description="Flash start address, hex (custom device only)")] = None,
    flash_end: Annotated[str | None, Field(description="Flash end address, hex (custom device only)")] = None,
    bus_hz: Annotated[str | None, Field(description="Leave unset/blank so the engine measures the bus clock")] = None,
    notes: Annotated[str | None, Field(description="Free text, e.g. the release name")] = None,
    replace: Annotated[bool, Field(description="Overwrite a board with the same name")] = False,
    select: Annotated[bool, Field(description="Pick it in the window afterwards")] = True,
    from_current: Annotated[bool, Field(description="Start from the Flash Tool's current settings and .s19")] = False,
) -> dict:
    """Add a board (product) to the drop-down. Unset fields default to the validated HCS08
    setup (device preset, 0x1820 / 0xC000-0xFFFF, bus measured). Giving a flash map without a
    device makes it 'custom'. Returns the saved board and any warnings (e.g. file not found)."""
    return _call("POST", "/boards/add", _clean({
        "name": name, "productPN": product_pn, "boardPN": board_pn, "mcu": mcu, "firmware": firmware,
        "sha256": sha256, "device": device, "target": target, "flashBase": flash_base,
        "flashStart": flash_start, "flashEnd": flash_end, "busHz": bus_hz, "notes": notes,
        "replace": replace, "select": select, "fromCurrent": from_current,
    }))


@mcp.tool()
def update_board(
    name: Annotated[str, Field(description="Existing board name")],
    new_name: str | None = None,
    product_pn: str | None = None,
    board_pn: str | None = None,
    mcu: str | None = None,
    firmware: Annotated[str | None, Field(description="New .s19 path; re-records the fingerprint unless sha256 is given")] = None,
    sha256: str | None = None,
    device: str | None = None,
    target: Literal["hcs08", "rs08", "hcs12", "cfv1"] | None = None,
    flash_base: str | None = None,
    flash_start: str | None = None,
    flash_end: str | None = None,
    bus_hz: str | None = None,
    notes: str | None = None,
    refresh_fingerprint: Annotated[bool, Field(description="Re-record the SHA-256 from the current firmware file")] = False,
) -> dict:
    """Change fields of a saved board; only the arguments given are changed."""
    return _call("POST", "/boards/update", _clean({
        "name": name, "newName": new_name, "productPN": product_pn, "boardPN": board_pn, "mcu": mcu,
        "firmware": firmware, "sha256": sha256, "device": device, "target": target,
        "flashBase": flash_base, "flashStart": flash_start, "flashEnd": flash_end, "busHz": bus_hz,
        "notes": notes, "refreshFingerprint": refresh_fingerprint or None,
    }))


@mcp.tool()
def delete_board(name: str) -> dict:
    """Remove a board from the drop-down (the firmware file is not touched). Ask the user first."""
    return _call("POST", "/boards/delete", {"name": name})


@mcp.tool()
def select_board(name: Annotated[str, Field(description="Board name; '' = manual settings")]) -> dict:
    """Pick a board in the window: sets device, flash map, bus clock and .s19. Returns status."""
    return _call("POST", "/boards/select", {"name": name})


@mcp.tool()
def reload_boards() -> dict:
    """Re-read Flash Boards.json after it was edited by hand."""
    return _call("POST", "/boards/reload")


# ---------------------------------------------------------------- settings / runs

@mcp.tool()
def set_settings(
    device: str | None = None,
    target: Literal["hcs08", "rs08", "hcs12", "cfv1"] | None = None,
    flash_base: str | None = None,
    flash_start: str | None = None,
    flash_end: str | None = None,
    bus_hz: Annotated[str | None, Field(description="'' = measure (recommended)")] = None,
    verbose: Annotated[bool | None, Field(description="Log USB packets (-v)")] = None,
    s19_path: Annotated[str | None, Field(description="Firmware .s19 to use ('~' allowed)")] = None,
    dump_addr: str | None = None,
    dump_count: str | None = None,
) -> dict:
    """Change the Flash Tool's settings by hand (only the arguments given). Prefer select_board;
    use this for one-off work. A flash map without a device switches the device to custom."""
    return _call("POST", "/settings", _clean({
        "device": device, "target": target, "flashBase": flash_base, "flashStart": flash_start,
        "flashEnd": flash_end, "busHz": bus_hz, "verbose": verbose, "s19Path": s19_path,
        "dumpAddr": dump_addr, "dumpCount": dump_count,
    }))


@mcp.tool()
def run_action(
    action: Annotated[Literal["info", "version", "connect", "dump", "read", "erase", "program", "program_norun"],
                      Field(description="info/version/connect/dump/read are read-only; erase/program/program_norun overwrite the chip")],
    confirm: Annotated[bool, Field(description="Required true for erase/program/program_norun, after the user agreed")] = False,
    out: Annotated[str | None, Field(description="read: the .s19 file to write ('~' allowed)")] = None,
    overwrite: Annotated[bool, Field(description="read: replace an existing file")] = False,
    addr: Annotated[str | None, Field(description="dump: start address, e.g. 0xFFFE")] = None,
    count: Annotated[str | None, Field(description="dump: number of bytes")] = None,
    wait: Annotated[bool, Field(description="Block until the action ends (a program takes ~2 min)")] = True,
    timeout: Annotated[int, Field(ge=1, le=900, description="Seconds to wait")] = 300,
) -> dict:
    """Run a USBDM engine action in the window (its output shows in the app). With wait, returns
    exit code, succeeded and the run's output; otherwise poll get_output."""
    return _call("POST", "/run", _clean({
        "action": action, "confirm": confirm, "out": os.path.expanduser(out) if out else None,
        "overwrite": overwrite, "addr": addr, "count": count, "wait": wait, "timeout": timeout,
    }), timeout=timeout + 30)


@mcp.tool()
def get_output(since: Annotated[int | None, Field(description="Character offset; default = start of the current/last run")] = None) -> dict:
    """Output pane text from an offset, the next offset to poll from, and the run state."""
    return _call("GET", "/output", query={"since": since})


@mcp.tool()
def clear_output() -> dict:
    """Clear the output pane (not while an action runs)."""
    return _call("POST", "/output/clear")


if __name__ == "__main__":
    mcp.run()
