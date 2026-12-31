#!/usr/bin/env python3
"""Inspect the bundled tool schemas or call Flutter Manager over localhost."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import time
import urllib.error
import urllib.request

CATALOG = Path(__file__).resolve().parents[1] / "references" / "tools.json"
PREFIX = "flutter_manager_"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tool", nargs="?", help="Short tool name or flutter_manager_<name>")
    offline = parser.add_mutually_exclusive_group()
    offline.add_argument("--list-tools", action="store_true", help="List tools without contacting the App")
    offline.add_argument("--describe", metavar="TOOL", help="Print the exact input schema offline")
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--args-json", help="Tool arguments as a JSON object")
    source.add_argument("--args-file", type=Path, help="UTF-8 JSON arguments")
    parser.add_argument("--project", dest="projectPath", help="Absolute managed project path")
    parser.add_argument("--device-id", dest="deviceId", help="Device explicitly selected by the user")
    parser.add_argument("--flavor")
    parser.add_argument("--run-mode", dest="runMode", choices=("debug", "release"))
    parser.add_argument("--task-id", dest="taskId")
    parser.add_argument("--tab-id", dest="tabId")
    parser.add_argument("--operation-id", dest="operationId")
    parser.add_argument("--open-console", dest="openConsole", action=argparse.BooleanOptionalAction)
    parser.add_argument("--tail", dest="tailChars", type=int)
    parser.add_argument("--after-cursor", dest="afterCursor", type=int)
    parser.add_argument("--after-log-length", dest="afterLogLength", type=int)
    parser.add_argument("--timeout-ms", dest="timeoutMs", type=int, help="Runtime long-poll timeout")
    parser.add_argument("--wait", action="store_true", help="Poll an operation, never resubmit it")
    parser.add_argument("--wait-seconds", default=600, type=int, help="Polling deadline in seconds")
    parser.add_argument("--host", default=os.environ.get("FLUTTER_MANAGER_HOST", "127.0.0.1"))
    parser.add_argument("--port", default=os.environ.get("FLUTTER_MANAGER_PORT", "17891"), type=int)
    parser.add_argument("--token", default=os.environ.get("FLUTTER_MANAGER_TOKEN", ""),
                        help="Prefer the FLUTTER_MANAGER_TOKEN environment variable")
    args = parser.parse_args()
    if bool(args.tool) == bool(args.describe or args.list_tools):
        parser.error("Choose a tool, --list-tools or --describe TOOL")
    return args


def validate(schema: dict, value: object, path: str) -> None:
    kind = schema["type"]
    if isinstance(kind, list):
        if value is None and "null" in kind:
            return
        kind = kind[0]
    types = {"object": dict, "array": list, "boolean": bool, "string": str, "integer": int}
    if type(value) is not types.get(kind):
        raise ValueError(f"{path} must be {kind}")
    if "enum" in schema and value not in schema["enum"]:
        raise ValueError(f"Unsupported value for {path}")
    if kind == "object":
        for key in schema["required"]:
            if key not in value:
                raise ValueError(f"Missing {path}.{key}")
        for key, item in value.items():
            if key not in schema["properties"]:
                raise ValueError(f"Unsupported argument {path}.{key}")
            validate(schema["properties"][key], item, f"{path}.{key}")
    elif kind == "array":
        for item in value:
            validate(schema["items"], item, path + "[]")
    elif kind == "integer":
        if value < schema.get("minimum", value) or value > schema.get("maximum", value):
            raise ValueError(f"{path} out of range")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def execute(args: argparse.Namespace, tool: str, payload: dict) -> dict:
    if args.host not in ("localhost", "127.0.0.1") or not 1 <= args.port <= 65535:
        raise ValueError("Flutter Manager requires a valid localhost port")
    if args.wait_seconds <= 0:
        raise ValueError("--wait-seconds must be positive")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    headers = {"Content-Type": "application/json"}
    if args.token:
        headers["Authorization"] = f"Bearer {args.token}"

    def call(route: str, params: dict, timeout: float = 40) -> dict:
        request = urllib.request.Request(
            f"http://{args.host}:{args.port}/tools/{route}",
            data=json.dumps(params).encode(), headers=headers, method="POST",
        )
        with opener.open(request, timeout=timeout) as response:
            data = json.load(response)
        if not isinstance(data, dict) or data.get("ok") is not True:
            raise ValueError(data.get("error", "Flutter Manager request failed")
                             if isinstance(data, dict) else "Invalid App response")
        return data

    if tool not in ("get_capabilities", "list_projects", "get_current_project",
                    "get_runtime_status", "list_running_projects", "read_console"):
        caps = call("get_capabilities", {})
        if caps.get("apiVersion") != 3 or tool not in caps.get("commands", []):
            raise ValueError("Flutter Manager API v3 required. Update the App and reconnect.")
    data = call(tool, payload)
    if not args.wait:
        return data
    operation = data.get("operationId")
    if tool in ("cancel_upload", "cancel_operation") and data.get("cancelRequested"):
        data = {"operationId": operation, "status": "running"}
    if not operation:
        if data.get("accepted"):
            raise ValueError("Missing operationId. Inspect list_operations before retrying.")
        return data
    deadline = time.monotonic() + args.wait_seconds
    while data.get("status") == "running" or (data.get("accepted") and not data.get("status")):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"Still pending. Resume with get_operation --operation-id {operation}")
        try:
            data = call("get_operation", {"operationId": operation}, min(remaining, 40))
        except (OSError, ValueError) as exc:
            raise ValueError(f"Polling failed. Resume with get_operation --operation-id {operation}") from exc
        if data.get("operationId") != operation or data.get("status") not in (
            "running", "success", "cancelled", "failed"
        ):
            raise ValueError(f"Invalid status response for operation {operation}")
        if data["status"] == "running":
            time.sleep(min(1, max(0, deadline - time.monotonic())))
    return data


def main() -> int:
    args = parse_args()
    try:
        schemas = json.loads(CATALOG.read_text(encoding="utf-8"))
        if args.list_tools:
            print("\n".join(schemas))
            return 0
        name = (args.describe or args.tool).removeprefix(PREFIX)
        if name not in schemas:
            raise ValueError("Unknown or unavailable Flutter Manager tool. See --list-tools.")
        if args.describe:
            print(json.dumps(schemas[name], ensure_ascii=False, indent=2))
            return 0
        payload = json.loads(args.args_file.read_text(encoding="utf-8") if args.args_file
                             else args.args_json if args.args_json is not None else "{}")
        if not isinstance(payload, dict):
            raise ValueError("Tool arguments must be a JSON object")
        for key in ("projectPath", "deviceId", "flavor", "runMode", "taskId", "tabId",
                    "operationId", "openConsole", "tailChars", "afterCursor", "afterLogLength", "timeoutMs"):
            value = getattr(args, key)
            if value is not None:
                payload[key] = value
        validate(schemas[name], payload, name)
        data = execute(args, name, payload)
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return int(data.get("status") in ("failed", "cancelled"))
    except urllib.error.HTTPError as error:
        try:
            message = json.load(error).get("error")
        except (ValueError, AttributeError):
            message = None
        print(message or str(error), file=sys.stderr)
    except (OSError, ValueError) as error:
        print(str(error), file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
