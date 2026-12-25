"""Bounded, non-secret results for the app's explicit Companion actions."""
import json
from pathlib import Path
import sys
from uuid import UUID

from .bridge import CompanionController
from .setup import NATIVE_HELPER


def capture_command(controller, action, operation=None):
    try:
        if action == "begin" and operation is None:
            return "started", controller.begin(replace=False)
        if action == "disconnect" and operation is None:
            controller.disconnect()
            return "disconnected", None
        if action not in ("status", "cancel") or not isinstance(operation, str) or str(UUID(operation)) != operation:
            return "failed", None
        result = controller.poll_status(operation, cancel=action == "cancel")
        if not result or result.get("expired"):
            return "expired", None
        if result.get("busy"):
            return "busy", None
        if result.get("cancelled"):
            return "cancelled", None
        if "receipt" in result:
            status = result["receipt"].get("status")
            return (status if status in ("imported", "storage_failed") else "failed"), None
        return ("extension_ready" if result.get("extension_ready") is True else "waiting"), None
    except BlockingIOError:
        return "busy", None
    except (ValueError, TypeError, OSError, KeyError):
        return "failed", None


def main(args):
    if not getattr(sys, "frozen", False) or Path(sys.executable).name != NATIVE_HELPER or not 1 <= len(args) <= 2:
        return 1
    status, operation = capture_command(CompanionController(), *args)
    print(json.dumps({"status": status, "operation": operation}))
    return 0
