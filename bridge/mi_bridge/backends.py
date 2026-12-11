"""MIoT property transports. The bridge uses the same property model for each."""

import asyncio
import base64
import json
import logging
from dataclasses import dataclass

import requests
from micloud import miutils

from .errors import DeviceError
from .shared_session import read_app_session
from vendor.mini_miio import AsyncMiIO

LOG = logging.getLogger(__name__)
REGIONS = {"cn", "de", "i2", "ru", "sg", "tw", "us"}


@dataclass(frozen=True)
class Property:
    siid: int
    piid: int

    def request(self, did):
        return {"did": did, "siid": self.siid, "piid": self.piid}


def results_by_property(rows, properties, *, write=False):
    if not isinstance(rows, list):
        raise DeviceError("MIoT 返回格式无效")
    expected = set(properties)
    result = {}
    rejected = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        siid, piid = row.get("siid"), row.get("piid")
        if type(siid) is not int or type(piid) is not int:
            continue
        prop = Property(siid, piid)
        if prop not in expected:
            continue
        code = row.get("code")
        if code == 0 and (write or "value" in row):
            result[prop] = row.get("value")
        elif write and code == 1:
            # Xiaomi code 1 means accepted, awaiting a device state update.
            result[prop] = None
        else:
            rejected.append(f"{prop.siid}.{prop.piid}: {code}")
    if write and result.keys() != expected:
        raise DeviceError("MIoT 写入未获确认" + ("（" + ", ".join(rejected) + "）" if rejected else ""))
    if not write and not result:
        raise DeviceError("MIoT 属性不可读" + ("（" + ", ".join(rejected) + "）" if rejected else ""))
    return result


class MockDevice:
    def __init__(self, values):
        self.values = values.copy()

    async def read(self, properties):
        return {prop: self.values[prop] for prop in properties if prop in self.values}

    async def write(self, changes):
        self.values.update(changes)


class LanDevice:
    def __init__(self, host, token, did=None):
        if len(token) != 32:
            raise ValueError("局域网设备 token 必须是 32 位十六进制")
        int(token, 16)
        self.client = AsyncMiIO(host, token, timeout=1.5)
        self.did = did

    def _request(self, prop):
        return prop.request(self.did or f"prop.{prop.siid}.{prop.piid}")

    async def _call(self, method, payload):
        response = await self.client.send(method, payload, tries=2)
        if not isinstance(response, dict) or "result" not in response:
            raise DeviceError("局域网设备未返回 MIoT 结果，请检查 IP、token 和型号")
        return response["result"]

    async def read(self, properties):
        payload = [self._request(prop) for prop in properties]
        return results_by_property(await self._call("get_properties", payload), properties)

    async def write(self, changes):
        payload = [{**self._request(prop), "value": value} for prop, value in changes.items()]
        results_by_property(await self._call("set_properties", payload), changes, write=True)


class Cloud:
    """Read an existing Xiaomi session and sign requests to the configured region."""

    def __init__(self, region, session_path, app_session_dir=None):
        if region not in REGIONS:
            raise ValueError("cloud.region 必须是 " + ", ".join(sorted(REGIONS)))
        self.url = "https://" + ("" if region == "cn" else f"{region}.") + "api.io.mi.com/app/"
        self.region = region
        self.session_path = session_path
        self.app_session_dir = app_session_dir
        self.lock = asyncio.Lock()
        self.reads_allowed = asyncio.Event()
        self.reads_allowed.set()
        self.priority_requests = 0

    def _credentials(self):
        try:
            document = None
            if self.app_session_dir is not None:
                document = read_app_session(self.app_session_dir, self.region)
            if document is None:
                document = json.loads(self.session_path.read_text(encoding="utf-8"))
            if not isinstance(document, dict):
                raise ValueError()
            credentials = document.get("data", document)
            if not isinstance(credentials, dict):
                raise ValueError()
            nested = credentials.get("serviceToken")
            if isinstance(nested, dict):
                credentials = nested
            uid = credentials.get("userId") or credentials.get("user_id")
            token = credentials.get("serviceToken") or credentials.get("service_token")
            security = credentials["ssecurity"]
            if not isinstance(token, str) or not token or not uid or not isinstance(security, str):
                raise ValueError()
            if not base64.b64decode(security, validate=True):
                raise ValueError()
            return str(uid), token, security, credentials.get("clientId")
        except (OSError, ValueError, TypeError, KeyError):
            raise DeviceError("米家云会话缺失或格式无效，请检查 cloud.session_file") from None

    def _post(self, endpoint, data):
        uid, token, security, client_id = self._credentials()
        url = self.url + endpoint
        nonce = miutils.gen_nonce()
        signed_nonce = miutils.signed_nonce(security, nonce)
        form = miutils.generate_enc_params(
            url, "POST", signed_nonce, nonce,
            {"data": json.dumps(data, ensure_ascii=False, separators=(",", ":"))}, security,
        )
        with miutils.get_session() as session:
            if isinstance(client_id, str) and client_id:
                session.cookies.set("deviceId", client_id)
            session.cookies.update({
                "userId": uid, "serviceToken": token, "yetAnotherServiceToken": token,
                "locale": "zh_CN", "channel": "MI_APP_STORE",
            })
            try:
                response = session.post(
                    url, data=form, timeout=(4, 8), allow_redirects=False,
                    headers={
                        "x-xiaomi-protocal-flag-cli": "PROTOCAL-HTTP2",
                        "Accept-Encoding": "identity",
                        "MIOT-ENCRYPT-ALGORITHM": "ENCRYPT-RC4",
                    },
                )
            except requests.RequestException:
                raise DeviceError("米家云连接失败或超时") from None
        if response.status_code in {401, 403}:
            raise DeviceError("米家云会话已失效或权限不足，请重新扫码并检查区服")
        if response.status_code != 200:
            raise DeviceError(f"米家云 HTTP {response.status_code}")
        try:
            try:
                payload = response.json()
            except ValueError:
                payload = json.loads(miutils.decrypt_rc4(signed_nonce, response.text))
            code = payload["code"]
        except (ValueError, KeyError, TypeError):
            raise DeviceError("无法解码米家云返回数据") from None
        if code in {2, 3}:
            raise DeviceError("米家云会话已失效，请重新扫码")
        if code != 0:
            raise DeviceError(f"米家云 API 错误码 {code}")
        return payload.get("result")

    async def request(self, endpoint, data, *, priority=False):
        # Keep one request in flight per account; controls and their readbacks precede queued polls.
        if priority or endpoint == "miotspec/prop/set":
            self.priority_requests += 1
            self.reads_allowed.clear()
            try:
                async with self.lock:
                    return await self._run_request(endpoint, data)
            finally:
                self.priority_requests -= 1
                if not self.priority_requests:
                    self.reads_allowed.set()

        while True:
            await self.reads_allowed.wait()
            async with self.lock:
                if self.reads_allowed.is_set():
                    return await self._run_request(endpoint, data)

    async def _run_request(self, endpoint, data):
        request = asyncio.create_task(asyncio.to_thread(self._post, endpoint, data))
        try:
            return await asyncio.shield(request)
        except asyncio.CancelledError:
            # Cancelling the coroutine cannot stop the HTTP worker. Keep the lock until it exits.
            await asyncio.gather(request, return_exceptions=True)
            raise

    async def devices(self):
        devices = {}
        errors = []
        try:
            legacy = await self.request("home/device_list", {
                "getVirtualModel": True, "getHuamiDevices": 1,
                "get_split_device": False, "support_smart_home": True,
            })
            devices.update((str(d["did"]), d) for d in (legacy or {}).get("list", []) if d.get("did"))
        except DeviceError as error:
            errors.append(error)
        try:
            merged = await self.request("v2/homeroom/gethome_merged", {
                "fg": True, "fetch_share": True, "fetch_share_dev": True,
                "fetch_cariot": True, "limit": 300, "app_ver": 7, "plat_form": 0,
            })
        except DeviceError as error:
            if not devices and errors:
                raise error
            LOG.warning("读取米家家庭列表失败，返回已找到的设备：%s", error)
            return list(devices.values())
        for home in (merged or {}).get("homelist", []):
            cursor = ""
            while True:
                try:
                    result = await self.request("v2/home/home_device_list", {
                        "home_owner": int(home.get("uid", 0)), "home_id": int(home["id"]),
                        "start_did": cursor, "limit": 300, "get_split_device": False,
                        "support_smart_home": True, "get_cariot_device": True, "get_third_device": True,
                    })
                except DeviceError as error:
                    if not devices:
                        raise
                    LOG.warning("部分家庭设备读取失败：%s", error)
                    break
                if not isinstance(result, dict):
                    break
                for device in result.get("device_info") or []:
                    if device.get("did"):
                        devices.setdefault(str(device["did"]), {}).update(device)
                next_cursor = str(result.get("max_did") or "")
                if not result.get("has_more") or not next_cursor or next_cursor == cursor:
                    break
                cursor = next_cursor
        if not devices and errors:
            raise errors[0]
        return list(devices.values())


class CloudDevice:
    def __init__(self, cloud, did):
        self.cloud = cloud
        self.did = did

    async def read(self, properties):
        return await self._read(properties, priority=False)

    async def read_after_write(self, properties):
        return await self._read(properties, priority=True)

    async def _read(self, properties, *, priority):
        result = await self.cloud.request("miotspec/prop/get", {
            "params": [prop.request(self.did) for prop in properties],
        }, priority=priority)
        return results_by_property(result, properties)

    async def write(self, changes):
        result = await self.cloud.request("miotspec/prop/set", {
            "params": [{**prop.request(self.did), "value": v} for prop, v in changes.items()],
        })
        results_by_property(result, changes, write=True)
