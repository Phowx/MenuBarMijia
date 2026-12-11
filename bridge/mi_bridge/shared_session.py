"""Read the service credentials supplied by MenuBarMijia for this bridge."""

import json
import os
import stat
import time

from .errors import DeviceError


def read_app_session(directory, region):
    path = directory / "app-cloud-session.json"
    try:
        with path.open(encoding="utf-8") as handle:
            metadata = os.fstat(handle.fileno())
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_mode & 0o077 or metadata.st_uid != os.getuid():
                raise DeviceError("MenuBarMijia 桥接会话文件权限无效")
            session = json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        raise DeviceError("无法读取 MenuBarMijia 的桥接会话") from error

    if not isinstance(session, dict) or not session.get("serviceToken"):
        raise DeviceError("请在 MenuBarMijia 中重新扫码登录米家")
    if session.get("region") != region:
        raise DeviceError("桥接区服与 MenuBarMijia 登录区服不一致，请检查 cloud.region")
    expiry = session.get("expiresAt")
    if isinstance(expiry, (int, float)) and expiry <= time.time():
        raise DeviceError("MenuBarMijia 的米家授权已过期，请在主程序重新扫码")
    return session
