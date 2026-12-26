"""MIoT property transports. The bridge uses the same property model for each."""

import asyncio
import base64
import json
import logging
from collections import deque
from dataclasses import dataclass

import requests
from micloud import miutils

from .errors import DeviceError, NetworkError, RejectedError, UnconfirmedWriteError
from .shared_session import BridgeRecoveryHint, read_app_session
from vendor.mini_miio import AsyncMiIO

LOG = logging.getLogger(__name__)
REGIONS = {"cn", "de", "i2", "ru", "sg", "tw", "us"}
POLL_BATCH_WINDOW = 0.1
CLOUD_PROPERTY_LIMIT = 100
LAN_PROPERTY_LIMIT = 12


@dataclass(frozen=True)
class Property:
    siid: int
    piid: int

    def request(self, did):
        return {"did": did, "siid": self.siid, "piid": self.piid}


def results_by_property(rows, properties, *, write=False):
    if not isinstance(rows, list):
        raise RejectedError("MIoT 返回格式无效")
    expected = set(properties)
    result = {}
    rejected = []
    codes = []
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
            if type(code) is int:
                codes.append(code)
    if write and result.keys() != expected:
        raise UnconfirmedWriteError(
            "MIoT 写入未获确认" + ("（" + ", ".join(rejected) + "）" if rejected else ""),
            codes=codes,
        )
    if not write and not result:
        raise DeviceError("MIoT 属性不可读" + ("（" + ", ".join(rejected) + "）" if rejected else ""))
    return result


def property_key(row):
    return row["did"], row["siid"], row["piid"]


class PropertyPoller:
    def __init__(self, fetch, limit):
        self.fetch = fetch
        self.limit = limit
        self.polls = deque()
        self.task = None
        self.closed = False

    async def read(self, params):
        if self.closed:
            raise DeviceError("设备轮询已关闭")
        future = asyncio.get_running_loop().create_future()
        self.polls.append(({property_key(item): item for item in params}, future))
        if self.task is None or self.task.done():
            self.task = asyncio.create_task(self._flush())
        return await future

    async def _flush(self):
        await asyncio.sleep(POLL_BATCH_WINDOW)
        while self.polls:
            batch = []
            params = {}
            while self.polls:
                keys, future = self.polls[0]
                if future.done():
                    self.polls.popleft()
                    continue
                if batch and len(params.keys() | keys.keys()) > self.limit:
                    break
                self.polls.popleft()
                params.update(keys)
                batch.append((keys, future))
            if not batch:
                break
            try:
                rows = await self.fetch(list(params.values()))
                if not isinstance(rows, list):
                    raise RejectedError("MIoT 返回格式无效")
                by_key = {
                    property_key(row): row for row in rows
                    if isinstance(row, dict) and isinstance(row.get("did"), str)
                    and type(row.get("siid")) is int and type(row.get("piid")) is int
                }
            except asyncio.CancelledError:
                for _, future in batch:
                    future.cancel()
                raise
            except Exception as error:
                for _, future in batch:
                    if not future.done():
                        future.set_exception(error)
            else:
                for keys, future in batch:
                    if not future.done():
                        future.set_result([by_key[key] for key in keys if key in by_key])

    async def close(self):
        self.closed = True
        if self.task is not None:
            self.task.cancel()
            await asyncio.gather(self.task, return_exceptions=True)
        while self.polls:
            _, future = self.polls.popleft()
            future.cancel()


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
        self.poller = None

    def _request(self, prop):
        return prop.request(self.did or f"prop.{prop.siid}.{prop.piid}")

    async def _call(self, method, payload):
        response = await self.client.send(method, payload, tries=2)
        if not isinstance(response, dict) or "result" not in response:
            raise DeviceError("局域网设备未返回 MIoT 结果，请检查 IP、token 和型号")
        return response["result"]

    async def _get(self, payload):
        return await self._call("get_properties", payload)

    def make_poller(self):
        return PropertyPoller(self._get, LAN_PROPERTY_LIMIT)

    async def read(self, properties):
        return results_by_property(await self._get([self._request(prop) for prop in properties]), properties)

    async def poll(self, properties):
        properties = tuple(properties)
        try:
            rows = await self.poller.read(self._request(prop) for prop in properties)
        except DeviceError:
            rows = []
        if len(rows) != len(properties):
            # Older gateways can reject batches or omit device identifiers.
            return await self.read(properties)
        return results_by_property(rows, properties)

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
        self.recovery_hint = BridgeRecoveryHint(app_session_dir)
        self.lock = asyncio.Lock()
        self.reads_allowed = asyncio.Event()
        self.reads_allowed.set()
        self.priority_requests = 0
        self.session = None
        self.default_cookies = None
        self.poller = PropertyPoller(self._get, CLOUD_PROPERTY_LIMIT)
        self.closed = False

    def _credentials(self):
        try:
            document = None
            if self.app_session_dir is not None:
                document = read_app_session(self.app_session_dir, self.region)
            generation = document.get("generation") if document else None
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
            return str(uid), token, security, credentials.get("clientId"), generation
        except (OSError, ValueError, TypeError, KeyError):
            raise RejectedError("米家云会话缺失或格式无效，请检查 cloud.session_file") from None

    def _post(self, endpoint, data):
        uid, token, security, client_id, generation = self._credentials()
        url = self.url + endpoint
        nonce = miutils.gen_nonce()
        signed_nonce = miutils.signed_nonce(security, nonce)
        form = miutils.generate_enc_params(
            url, "POST", signed_nonce, nonce,
            {"data": json.dumps(data, ensure_ascii=False, separators=(",", ":"))}, security,
        )
        if self.session is None:
            self.session = miutils.get_session()
            self.default_cookies = self.session.cookies.copy()
        # Keep the connection pool, but rebuild cookies from the latest credentials.
        self.session.cookies = self.default_cookies.copy()
        cookies = {
            "userId": uid, "serviceToken": token, "yetAnotherServiceToken": token,
            "locale": "zh_CN", "channel": "MI_APP_STORE",
        }
        if isinstance(client_id, str) and client_id:
            cookies["deviceId"] = client_id
        try:
            response = self.session.post(
                url, data=form, cookies=cookies, timeout=(4, 8), allow_redirects=False,
                headers={
                    "x-xiaomi-protocal-flag-cli": "PROTOCAL-HTTP2",
                    "Accept-Encoding": "identity",
                    "MIOT-ENCRYPT-ALGORITHM": "ENCRYPT-RC4",
                },
            )
        except requests.RequestException:
            self._close_session()
            raise NetworkError("米家云连接失败或超时") from None
        if endpoint == "miotspec/prop/get":
            upgrade = response.status_code == 426 and bool(response.headers.get("Upgrade", "").strip())
            self.recovery_hint.observe(generation, response.status_code, upgrade)
        if response.status_code in {401, 403}:
            raise RejectedError(
                "米家云会话已失效或权限不足，请重新扫码并检查区服",
                codes=(response.status_code,),
            )
        if response.status_code != 200:
            raise RejectedError(f"米家云 HTTP {response.status_code}", codes=(response.status_code,))
        try:
            try:
                payload = response.json()
            except ValueError:
                payload = json.loads(miutils.decrypt_rc4(signed_nonce, response.text))
            code = payload["code"]
        except (ValueError, KeyError, TypeError):
            raise RejectedError("无法解码米家云返回数据") from None
        if code in {2, 3}:
            raise RejectedError("米家云会话已失效，请重新扫码", codes=(code,))
        if code != 0:
            raise RejectedError(f"米家云 API 错误码 {code}", codes=(code,))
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
        if self.closed:
            raise RejectedError("米家云连接已关闭")
        request = asyncio.create_task(asyncio.to_thread(self._post, endpoint, data))
        try:
            return await asyncio.shield(request)
        except asyncio.CancelledError:
            # Cancelling the coroutine cannot stop the HTTP worker. Keep the lock until it exits.
            await asyncio.gather(request, return_exceptions=True)
            raise

    async def _get(self, params):
        return await self.request("miotspec/prop/get", {"params": params})

    def _close_session(self):
        if self.session is not None:
            self.session.close()
            self.session = None
            self.default_cookies = None

    async def close(self):
        self.closed = True
        await self.poller.close()
        async with self.lock:
            self._close_session()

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

    async def poll(self, properties):
        properties = tuple(properties)
        rows = await self.cloud.poller.read(prop.request(self.did) for prop in properties)
        return results_by_property(rows, properties)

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
