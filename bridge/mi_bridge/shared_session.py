"""Read the service credentials supplied by MenuBarMijia for this bridge."""

import json
import logging
import os
import stat
import tempfile
import time
import uuid
from pathlib import Path

from .errors import RejectedError

LOG = logging.getLogger(__name__)


def read_app_session(directory, region):
    path = directory / "app-cloud-session.json"
    try:
        with path.open(encoding="utf-8") as handle:
            metadata = os.fstat(handle.fileno())
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_mode & 0o077 or metadata.st_uid != os.getuid():
                raise RejectedError("MenuBarMijia 桥接会话文件权限无效")
            session = json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        raise RejectedError("无法读取 MenuBarMijia 的桥接会话") from error

    if not isinstance(session, dict) or not session.get("serviceToken"):
        raise RejectedError("请在 MenuBarMijia 中重新扫码登录米家")
    if session.get("region") != region:
        raise RejectedError("桥接区服与 MenuBarMijia 登录区服不一致，请检查 cloud.region")
    expiry = session.get("expiresAt")
    if isinstance(expiry, (int, float)) and expiry <= time.time():
        raise RejectedError("MenuBarMijia 的米家授权已过期，请在主程序重新扫码")
    return session


class BridgeRecoveryHint:
    """One HTTP worker per Cloud. Report only consecutive ambiguous read failures."""

    def __init__(self, directory):
        self.directory = directory
        self.previous = None
        self.next_hint = 0

    def observe(self, generation, status, upgrade=False):
        try:
            current = str(uuid.UUID(generation)).upper() if generation else None
        except (TypeError, ValueError, AttributeError):
            current = None
        if status != 426 or upgrade or not current:
            if self.previous:
                try:
                    (self.directory / "app-cloud-426").unlink(missing_ok=True)
                except OSError:
                    pass
            self.previous = None
            return
        if current != self.previous:
            self.previous = current
            self.next_hint = 0
            return
        now = time.monotonic()
        if now < self.next_hint:
            return
        self.next_hint = now + 300
        try:
            with tempfile.TemporaryDirectory(dir=self.directory) as staging:
                temporary = Path(staging) / "hint"
                temporary.write_bytes(current.encode("ascii"))
                temporary.chmod(0o600)
                temporary.replace(self.directory / "app-cloud-426")
            LOG.info("桥接连续收到 HTTP 426，已请求主程序核实")
        except OSError:
            LOG.warning("无法通知主程序核实 HTTP 426")
