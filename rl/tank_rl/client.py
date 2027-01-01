"""同步 TCP 客户端，用于连接游戏的本地 RL 服务。"""

from __future__ import annotations

import socket
import time
from collections import deque
from typing import Any, Callable

from .protocol import FrameDecoder, ProtocolError, encode_json


class RLServerError(ProtocolError):
    """服务端返回的结构化错误。"""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.server_message = message


class RLClient:
    """单个席位、单线程、同步的 RL 协议客户端。"""

    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 27045,
        *,
        connect_timeout: float = 30.0,
        socket_timeout: float = 0.25,
    ) -> None:
        self.host = host
        self.port = port
        self.connect_timeout = connect_timeout
        self.socket_timeout = socket_timeout
        self._socket: socket.socket | None = None
        self._decoder = FrameDecoder()
        self._pending: deque[dict[str, Any]] = deque()
        self._seq = 0
        self.slot = -1
        self.slot_claimed = False
        self.match_id: str | None = None
        self.available_slots: list[int] = []
        self.welcome: dict[str, Any] = {}
        self.training_config: dict[str, Any] = {}
        self.last_observation: dict[str, Any] | None = None

    @property
    def connected(self) -> bool:
        return self._socket is not None

    def connect(self, timeout: float | None = None) -> None:
        if self._socket is not None:
            return
        deadline = time.monotonic() + (self.connect_timeout if timeout is None else timeout)
        last_error: OSError | None = None
        while time.monotonic() < deadline:
            try:
                sock = socket.create_connection(
                    (self.host, self.port),
                    timeout=min(1.0, max(0.05, deadline - time.monotonic())),
                )
                sock.settimeout(self.socket_timeout)
                self._socket = sock
                self._decoder = FrameDecoder()
                self._pending.clear()
                return
            except OSError as exc:
                last_error = exc
                time.sleep(min(0.1, max(0.0, deadline - time.monotonic())))
        raise ConnectionError(
            f"无法连接本地 RL 服务 {self.host}:{self.port}，请确认游戏已启动。"
        ) from last_error

    def close(self) -> None:
        if self._socket is not None:
            try:
                self._socket.close()
            finally:
                self._socket = None
        self.slot_claimed = False
        self.slot = -1

    def send(self, payload: dict[str, Any]) -> None:
        self.connect()
        assert self._socket is not None
        try:
            self._socket.sendall(encode_json(payload))
        except OSError as exc:
            self.close()
            raise ConnectionError("发送 RL 控制消息失败。") from exc

    def receive(self, timeout: float = 10.0) -> dict[str, Any]:
        if self._pending:
            return self._ingest(self._pending.popleft())
        self.connect()
        assert self._socket is not None
        deadline = time.monotonic() + max(0.001, timeout)
        while True:
            try:
                chunk = self._socket.recv(65536)
            except socket.timeout:
                if time.monotonic() >= deadline:
                    raise TimeoutError("等待 RL 服务端消息超时。")
                continue
            except OSError as exc:
                self.close()
                raise ConnectionError("接收 RL 服务端消息失败。") from exc
            if not chunk:
                self.close()
                raise ConnectionError("RL 服务端已关闭连接。")
            self._decoder.feed(chunk)
            while True:
                message = self._decoder.pop()
                if message is None:
                    break
                self._pending.append(message)
            if self._pending:
                return self._ingest(self._pending.popleft())
            if time.monotonic() >= deadline:
                raise TimeoutError("等待 RL 服务端消息超时。")

    def _ingest(self, message: dict[str, Any]) -> dict[str, Any]:
        kind = str(message.get("type", ""))
        if kind == "welcome":
            self.welcome = message.copy()
            training_config = message.get("training_config", {})
            self.training_config = training_config.copy() if isinstance(training_config, dict) else {}
            self.match_id = str(message.get("match_id", "")) or None
            self.available_slots = _slot_list(message.get("available_slots"))
        elif kind == "available_slots_changed":
            if message.get("match_id"):
                self.match_id = str(message["match_id"])
            self.available_slots = _slot_list(message.get("available_slots"))
        elif kind == "claim_ack":
            self.slot = int(message.get("slot", -1))
            self.slot_claimed = self.slot >= 0
            if message.get("match_id"):
                self.match_id = str(message["match_id"])
        elif kind == "match_end":
            self.slot_claimed = False
            self.slot = -1
            self.available_slots = []
        elif kind == "observation":
            self.last_observation = message
        elif kind == "error":
            raise RLServerError(
                str(message.get("code", "server_error")),
                str(message.get("message", "服务端返回错误。")),
            )
        return message

    def wait_for(
        self,
        predicate: Callable[[dict[str, Any]], bool],
        timeout: float = 10.0,
    ) -> dict[str, Any]:
        deadline = time.monotonic() + max(0.001, timeout)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待指定 RL 消息超时。")
            message = self.receive(remaining)
            if predicate(message):
                return message

    def wait_for_training_match(self, timeout: float, previous_match_id: str | None = None) -> None:
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待新的强化学习对局超时。")
            try:
                self.connect(timeout=remaining)
                welcome = self.wait_for(
                    lambda message: message.get("type") == "welcome"
                    and bool(message.get("match_id"))
                    and message.get("match_id") != previous_match_id,
                    timeout=deadline - time.monotonic(),
                )
            except ConnectionError:
                # 服务端可能尚未清理上一局的连接。
                time.sleep(min(0.05, max(0.0, deadline - time.monotonic())))
                continue
            if not welcome.get("fixed_step_ticks") or not welcome.get("restart_round"):
                raise RuntimeError("当前 Godot 版本缺少训练协议更新，请重启更新后的游戏。")
            return

    def wait_for_slot(
        self, slot: int, timeout: float = 10.0, *, previous_match_id: str | None = None
    ) -> dict[str, Any]:
        if self.match_id and self.match_id != previous_match_id and slot in self.available_slots:
            return {"type": "available", "available_slots": list(self.available_slots)}
        return self.wait_for(
            lambda message: message.get("type") in {"welcome", "available_slots_changed"}
            and bool(message.get("match_id"))
            and message.get("match_id") != previous_match_id
            and slot in _slot_list(message.get("available_slots")),
            timeout,
        )

    def claim(self, slot: int, timeout: float = 10.0, *, fixed_step: bool = False) -> dict[str, Any]:
        self.send({"type": "claim", "slot": int(slot), "fixed_step": fixed_step})
        ack = self.wait_for(
            lambda message: message.get("type") == "claim_ack"
            and int(message.get("slot", -1)) == int(slot),
            timeout,
        )
        self.slot = int(slot)
        self.slot_claimed = True
        self._seq = 0
        if ack.get("match_id"):
            self.match_id = str(ack["match_id"])
        return ack

    def set_observation(
        self,
        *,
        include_frame: bool = False,
        state_hz: float = 60.0,
        frame_hz: float = 0.0,
        timeout: float = 5.0,
    ) -> dict[str, Any]:
        self.send({
            "type": "set_observation",
            "include_frame": bool(include_frame),
            "state_hz": float(state_hz),
            "frame_hz": float(frame_hz),
        })
        return self.wait_for(lambda message: message.get("type") == "observation_settings_ack", timeout)

    def set_training_target(self, target_rounds: int, timeout: float = 5.0) -> dict[str, Any]:
        if not self.slot_claimed:
            raise RuntimeError("尚未认领 RL 席位。")
        target_rounds = int(target_rounds)
        if target_rounds < 0 or target_rounds > 2_147_483_647:
            raise ValueError("target_rounds 必须在 0..2147483647 范围内。")
        payload: dict[str, Any] = {
            "type": "set_training_target",
            "target_rounds": target_rounds,
        }
        if self.match_id:
            payload["match_id"] = self.match_id
        self.send(payload)
        return self.wait_for(lambda message: message.get("type") == "training_target_ack", timeout)

    def wait_observation(
        self,
        timeout: float = 10.0,
        *,
        match_id: str | None = None,
        after_tick: int = -1,
        controls: dict[int, int] | None = None,
    ) -> dict[str, Any]:
        def matches(message: dict[str, Any]) -> bool:
            if message.get("type") == "match_end" and match_id is not None:
                raise RuntimeError("强化学习对局已经切换或关闭。")
            if message.get("type") != "observation":
                return False
            if match_id is not None and message.get("match_id") != match_id:
                return False
            tick = int(message.get("physics_tick", -1))
            if controls is None:
                return after_tick < 0 or tick > after_tick
            if message.get("phase") == "round_finished":
                return tick >= after_tick
            applied = message.get("applied_controls")
            if not isinstance(applied, dict):
                raise RuntimeError("当前 Godot 版本缺少 RL 动作确认，请重启更新后的游戏。")
            return tick > after_tick and all(
                int(applied.get(str(slot), -1)) >= sequence for slot, sequence in controls.items()
            )

        return self.wait_for(matches, timeout)

    def advance_step(
        self,
        actions: dict[int, tuple[float, float, bool]],
        *,
        timeout: float,
    ) -> dict[str, Any]:
        if not self.slot_claimed or not self.match_id:
            raise RuntimeError("尚未认领固定步进训练席位。")
        self._seq += 1
        sequence = self._seq
        match_id = self.match_id
        self.send({
            "type": "step",
            "seq": sequence,
            "match_id": match_id,
            "actions": {
                str(slot): {"throttle": throttle, "steering": steering, "fire": fire}
                for slot, (throttle, steering, fire) in actions.items()
            },
        })

        def matches(message: dict[str, Any]) -> bool:
            if message.get("type") == "match_end" and message.get("match_id") == match_id:
                raise RuntimeError("强化学习对局已经切换或关闭。")
            return (
                message.get("type") == "observation"
                and message.get("match_id") == match_id
                and message.get("step_seq") == sequence
            )

        return self.wait_for(matches, timeout)

    def send_control(
        self,
        *,
        throttle: float,
        steering: float,
        fire: bool,
    ) -> int:
        if not self.slot_claimed:
            raise RuntimeError("尚未认领 RL 席位。")
        self._seq += 1
        payload: dict[str, Any] = {
            "type": "control",
            "seq": self._seq,
            "throttle": float(throttle),
            "steering": float(steering),
            "fire": bool(fire),
        }
        if self.match_id:
            payload["match_id"] = self.match_id
        self.send(payload)
        return self._seq

    def request_next_round(self, timeout: float = 5.0, *, restart: bool = False, seed: int | None = None) -> dict[str, Any]:
        command = "restart_round" if restart else "next_round"
        payload: dict[str, Any] = {"type": command}
        if seed is not None:
            if not 0 <= seed <= 2147483647:
                raise ValueError("seed 必须在 0..2147483647 范围内。")
            payload["seed"] = int(seed)
        previous_match_id = self.match_id
        if previous_match_id:
            payload["match_id"] = previous_match_id
        self.send(payload)
        deadline = time.monotonic() + max(0.001, timeout)
        result: dict[str, Any] = {}
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待强化学习下一局确认超时。")
            message = self.receive(remaining)
            kind = str(message.get("type", ""))
            if kind == f"{command}_ack":
                result = message
                break
            # 场景切换可能先于确认包到达，连接断开或新比赛欢迎包同样说明
            # 下一局已经开始，不应再等待到超时。
            if kind == "match_end":
                result = message
                break
            new_match_id = str(message.get("match_id", ""))
            if kind in {"welcome", "available_slots_changed"} and new_match_id and new_match_id != previous_match_id:
                result = message
                break
        # 下一局会重建竞技场并清空服务端席位绑定。
        self.slot_claimed = False
        self.slot = -1
        self.available_slots = []
        return result


def _slot_list(value: Any) -> list[int]:
    if not isinstance(value, list):
        return []
    result: list[int] = []
    for item in value:
        try:
            result.append(int(item))
        except (TypeError, ValueError):
            continue
    return result
