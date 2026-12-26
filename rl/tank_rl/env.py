"""Gymnasium 环境：连接本地 Godot RL 服务并训练单个坦克。"""

from __future__ import annotations

import copy
import time
from typing import Any

import gymnasium as gym
import numpy as np
from gymnasium import spaces

from .client import RLClient, RLServerError
from .launcher import GameLauncher
from .observation import ObservationBuilder, ObservationConfig
from .reward import RewardCalculator, RewardConfig


DEFAULT_CONFIG: dict[str, Any] = {
    "host": "127.0.0.1",
    "port": 27045,
    "slot": 0,
    "opponents": [1],
    "team_mode": "duel",
    "target_rounds": 0,
    "health": 3,
    "random_maze": True,
    "map_density": 1,
    "team_damage": True,
    "state_hz": 60.0,
    "frame_hz": 0.0,
    "include_frame": False,
    "time_scale": 1.0,
    "observation": {
        "grid_size": 48,
        "max_projectiles": 10,
        "include_raw_state": True,
        "bullet_threat_radius": 72.0,
    },
    "reward": {
        "enemy_damage": 0.45,
        "enemy_kill": 3.0,
        "ally_damage": -0.25,
        "self_damage": -0.35,
        "damage_taken": -0.30,
        "death": -3.0,
        "enemy_approach": 0.85,
        "enemy_approach_clip": 0.08,
        "enemy_visibility": 0.12,
        "navigation_grid_size": 48,
        "bullet_avoidance": 0.90,
        "bullet_danger": -0.06,
        "bullet_evaded": 0.35,
        "bullet_threat_radius": 72.0,
        "bullet_evasion_window": 0.75,
        "round_win": 5.0,
        "round_loss": -2.0,
        "round_draw": -0.25,
        "fire": -0.04,
        "blocked_fire": -0.02,
        "wall_bounce": 0.0,
        "movement": 0.0,
        "time": -0.0002,
    },
    "launch_game": True,
    "headless": True,
    "executable": None,
    "game_path": None,
    "connect_timeout": 30.0,
    "step_timeout": 8.0,
    "max_episode_steps": 3000,
    "log_dir": "logs",
}


class TankRLEnv(gym.Env):
    """单个 RL 席位的同步环境。

    每个 ``step`` 推进固定数量的游戏物理步，并返回该步结束时的状态。
    """

    metadata = {"render_modes": []}

    def __init__(self, config: dict[str, Any] | None = None) -> None:
        super().__init__()
        self.config = _merge(DEFAULT_CONFIG, config or {})
        self.slot = int(self.config["slot"])
        if self.slot < 0 or self.slot > 3:
            raise ValueError("slot 必须在 0..3 范围内。")
        obs_config = ObservationConfig(**_known_kwargs(ObservationConfig, self.config["observation"]))
        reward_config = RewardConfig(**_known_kwargs(RewardConfig, self.config["reward"]))
        self.observation_builder = ObservationBuilder(obs_config)
        self.reward_calculator = RewardCalculator(reward_config)
        self.action_space = spaces.MultiDiscrete([3, 5, 2])
        self.observation_space = spaces.Box(
            low=-1.0,
            high=1.0,
            shape=(self.observation_builder.size,),
            dtype=np.float32,
        )
        self._client: RLClient | None = None
        self._launcher: GameLauncher | None = None
        self._state: dict[str, Any] | None = None
        self._episode_steps = 0
        self._episode_return = 0.0
        self._last_info: dict[str, Any] = {}

    @property
    def last_state(self) -> dict[str, Any] | None:
        return self._state

    def reset(
        self,
        *,
        seed: int | None = None,
        options: dict[str, Any] | None = None,
    ) -> tuple[np.ndarray, dict[str, Any]]:
        super().reset(seed=seed)
        self._ensure_game()
        previous_match_id = self._state.get("match_id") if self._state else None
        if self._state is not None:
            self._advance_round(restart=self._state.get("phase") != "round_finished", seed=seed)
        self._ensure_claimed(previous_match_id)
        state = self._wait_running()
        if seed is not None and previous_match_id is None:
            self._advance_round(restart=True, seed=seed)
            self._ensure_claimed(state.get("match_id"))
            state = self._wait_running()
        self._state = state
        self._episode_steps = 0
        self._episode_return = 0.0
        observation = self.observation_builder.build(state)
        self.reward_calculator.reset_episode()
        self._last_info = self.observation_builder.info(
            state,
            {
                "episode_steps": 0,
                "episode_return": 0.0,
                "phase": state.get("phase"),
                "reward_breakdown": {},
            },
        )
        return observation, self._last_info

    def step(self, action: np.ndarray | list[int] | tuple[int, ...]) -> tuple[np.ndarray, float, bool, bool, dict[str, Any]]:
        if self._client is None or not self._client.slot_claimed:
            raise RuntimeError("环境尚未 reset 或 RL 席位已失效。")
        throttle, steering, fire = self._decode_action(action)
        previous = self._state
        current = self._client.advance_step(
            {self.slot: (throttle, steering, fire)},
            timeout=float(self.config["step_timeout"]),
        )
        terminated = str(current.get("phase")) == "round_finished"
        reward, breakdown = self.reward_calculator.compute(previous, current, terminated=terminated)
        self._episode_steps += 1
        self._episode_return += reward
        self._state = current
        truncated = not terminated and self._episode_steps >= int(self.config["max_episode_steps"])
        observation = self.observation_builder.build(current)
        self._last_info = self.observation_builder.info(
            current,
            {
                "episode_steps": self._episode_steps,
                "episode_return": self._episode_return,
                "phase": current.get("phase"),
                "reward_breakdown": breakdown,
            },
        )
        return observation, float(reward), terminated, truncated, self._last_info

    def render(self) -> None:
        return None

    def close(self) -> None:
        if self._client is not None:
            self._client.close()
            self._client = None
        if self._launcher is not None:
            self._launcher.stop()
            self._launcher = None

    def _ensure_game(self) -> None:
        if not bool(self.config.get("launch_game", True)):
            return
        if self._launcher is None:
            self._launcher = GameLauncher({
                "executable": self.config.get("executable"),
                "game_path": self.config.get("game_path"),
                "headless": self.config.get("headless", True),
                "port": self.config.get("port", 27045),
                "rl_slots": [self.slot],
                "ai_slots": [
                    slot for slot in self.config.get("opponents", [1]) if int(slot) != self.slot
                ],
                "health": self.config.get("health", 3),
                "rounds": 1,
                "random_maze": self.config.get("random_maze", True),
                "map_density": self.config.get("map_density", 1),
                "team_damage": self.config.get("team_damage", True),
                "time_scale": self.config.get("time_scale", 1.0),
                "log_dir": self.config.get("log_dir", "logs/godot"),
            })
            self._launcher.start()
        elif self._launcher.process is not None and self._launcher.process.poll() is not None:
            raise RuntimeError("Godot 训练进程已经退出，请查看 logs/godot 中的日志。")

    def _ensure_client(self) -> None:
        if self._client is None:
            self._client = RLClient(
                host=str(self.config.get("host", "127.0.0.1")),
                port=int(self.config.get("port", 27045)),
                connect_timeout=float(self.config.get("connect_timeout", 30.0)),
            )
            self._client.connect()
        elif not self._client.connected:
            self._client.connect()

    def _ensure_claimed(self, previous_match_id: str | None = None) -> None:
        self._ensure_client()
        assert self._client is not None
        if self._client.slot_claimed and self._client.slot == self.slot:
            return
        timeout = float(self.config.get("connect_timeout", 30.0))
        self._client.wait_for_training_match(timeout, previous_match_id)
        self._client.wait_for_slot(self.slot, timeout=timeout, previous_match_id=previous_match_id)
        self._client.set_observation(
            include_frame=bool(self.config.get("include_frame", False)),
            state_hz=max(1.0, float(self.config.get("state_hz", 60.0))),
            frame_hz=float(self.config.get("frame_hz", 0.0)),
        )
        self._client.claim(self.slot, timeout=timeout, fixed_step=True)

    def _wait_running(self) -> dict[str, Any]:
        self._ensure_client()
        assert self._client is not None
        timeout = float(self.config.get("connect_timeout", 30.0))
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待训练对局进入 running 阶段超时。")
            message = self._client.wait_observation(timeout=remaining, match_id=self._client.match_id)
            phase = str(message.get("phase", ""))
            if phase == "running":
                # 固定步模式只推送一次首帧，先消费首帧再等待设置确认。
                target_rounds = int(self.config.get("target_rounds", 0) or 0)
                if target_rounds > 0:
                    self._client.set_training_target(
                        target_rounds, timeout=max(0.1, deadline - time.monotonic())
                    )
                    message.setdefault("match", {})["target_rounds"] = target_rounds
                return message
            if phase == "round_finished":
                self._advance_round()
                self._ensure_claimed(message.get("match_id"))

    def _advance_round(self, *, restart: bool = False, seed: int | None = None) -> None:
        if self._client is None:
            return
        try:
            if self._client.slot_claimed:
                self._client.request_next_round(
                    timeout=float(self.config.get("step_timeout", 8.0)), restart=restart, seed=seed
                )
        except (ConnectionError, TimeoutError):
            pass
        except RLServerError as exc:
            if exc.code not in {"match_mismatch", "match_not_ready", "claim_required"}:
                raise
        finally:
            self._client.close()
            self._client = None
        self._state = None

    def _decode_action(self, action: np.ndarray | list[int] | tuple[int, ...]) -> tuple[float, float, bool]:
        values = np.asarray(action, dtype=np.int64).reshape(-1)
        if values.size != 3:
            raise ValueError("动作必须是 MultiDiscrete([3, 5, 2])。")
        throttle_values = (-1.0, 0.0, 1.0)
        steering_values = (-1.0, -0.5, 0.0, 0.5, 1.0)
        throttle_index = int(np.clip(values[0], 0, 2))
        steering_index = int(np.clip(values[1], 0, 4))
        fire = bool(int(np.clip(values[2], 0, 1)))
        return throttle_values[throttle_index], steering_values[steering_index], fire


def _merge(base: dict[str, Any], override: dict[str, Any]) -> dict[str, Any]:
    result = copy.deepcopy(base)
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(result.get(key), dict):
            result[key] = _merge(result[key], value)
        else:
            result[key] = copy.deepcopy(value)
    return result


def _known_kwargs(dataclass_type: Any, values: dict[str, Any]) -> dict[str, Any]:
    import dataclasses

    names = {field.name for field in dataclasses.fields(dataclass_type)}
    return {key: value for key, value in values.items() if key in names}
