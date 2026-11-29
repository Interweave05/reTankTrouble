"""《坦克动动荡》本地 RL TCP 协议的编解码工具。"""

from __future__ import annotations

import json
import struct
from collections import deque
from typing import Any

MAX_MESSAGE_BYTES = 64 * 1024


class ProtocolError(RuntimeError):
    """协议层错误。"""


class FrameDecoder:
    """增量解析 4 字节大端长度前缀的 JSON 帧。"""

    def __init__(self) -> None:
        self._buffer = bytearray()

    def feed(self, data: bytes) -> None:
        if data:
            self._buffer.extend(data)

    def pop(self) -> dict[str, Any] | None:
        if len(self._buffer) < 4:
            return None
        size = struct.unpack(">I", self._buffer[:4])[0]
        if size <= 0 or size > MAX_MESSAGE_BYTES * 16:
            raise ProtocolError(f"无效的帧长度: {size}")
        if len(self._buffer) < 4 + size:
            return None
        body = bytes(self._buffer[4 : 4 + size])
        del self._buffer[: 4 + size]
        try:
            message = json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ProtocolError("服务端返回了无效的 UTF-8 JSON。") from exc
        if not isinstance(message, dict):
            raise ProtocolError("服务端消息必须是 JSON 对象。")
        return message


def encode_json(payload: dict[str, Any]) -> bytes:
    """编码一条长度前缀 JSON 消息。"""

    body = json.dumps(
        payload,
        ensure_ascii=False,
        separators=(",", ":"),
        allow_nan=False,
    ).encode("utf-8")
    if len(body) > MAX_MESSAGE_BYTES:
        raise ProtocolError(f"客户端消息超过 {MAX_MESSAGE_BYTES} 字节。")
    return struct.pack(">I", len(body)) + body


def drain_messages(decoder: FrameDecoder) -> deque[dict[str, Any]]:
    """取出解码器中当前所有完整消息。"""

    result: deque[dict[str, Any]] = deque()
    while True:
        message = decoder.pop()
        if message is None:
            return result
        result.append(message)
