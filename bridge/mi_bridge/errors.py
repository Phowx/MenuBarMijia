class DeviceError(Exception):
    """A device or cloud service did not perform the requested operation."""

    summary = "设备操作失败"

    def __init__(self, message="", *, codes=()):
        super().__init__(message)
        # Only keep numeric backend codes in the fixed safe summary.
        self.codes = tuple(code for code in codes if type(code) is int)

    def safe_summary(self):
        if not self.codes:
            return self.summary
        return f"{self.summary}（{', '.join(map(str, self.codes))}）"


class UnconfirmedWriteError(DeviceError):
    """MIoT write response did not confirm all requested properties."""

    summary = "MIoT 写入未获确认"


class NetworkError(DeviceError):
    """Cloud request failed or timed out; the write result is uncertain."""

    summary = "米家云连接失败或超时"


class RejectedError(DeviceError):
    """Explicit authentication, protocol or server rejection; do not retry."""

    summary = "米家云明确拒绝请求"
