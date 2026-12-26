"""在本地对局中联合控制同一队伍的 RL 席位。"""

from __future__ import annotations

import copy
import time
from typing import Any

import gymnasium as gym
import numpy as np
from gymnasium import spaces

from .client import RLClient, RLServerError
from .launcher import GameLauncher
from .metrics import EpisodeMetrics
from .observation import ObservationBuilder, ObservationConfig
from .reward import RewardCalculator, RewardConfig


SLOT_COUNT = 4
ACTION_DIMS = (3, 5, 2)

DEFAULT_CONFIG: dict[str, Any] = {
    "host": "127.0.0.1",
    "port": 27045,
    "slots": "auto",
    "max_agents": SLOT_COUNT,
    "state_hz": 60.0,
    "frame_hz": 0.0,
    "include_frame": False,
    "reward_mode": "sum",
    "target_rounds": 0,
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
    "launch_game": False,
    "headless": True,
    "parallel_games": 1,
    "executable": None,
    "game_path": None,
    "auto_launch": {
        "rl_slots": [0, 1, 2],
        "ai_slots": [3],
        "alliances": [0, 0, 0, 1],
        "time_scale": 1.0,
    },
    # 兼容旧配置；新配置应使用 auto_launch。
    "rl_slots": [0],
    "ai_slots": None,
    "alliances": None,
    "health": 3,
    "random_maze": True,
    "map_density": 1,
    "team_damage": True,
    "connect_timeout": 60.0,
    "step_timeout": 8.0,
    "max_episode_steps": 3000,
    "log_dir": "logs",
}


class TankRLMultiEnv(gym.Env):
    """共享策略的联合多智能体环境。

    训练入口从房间布局选定一支队伍，并用一条连接发送该队伍的联合动作。
    其余 RL 席位由内置 AI 操作。

    `action` 是长度为 ``3 * len(action_slots)`` 的 MultiDiscrete 向量，
    每 3 维按顺序对应一个受控席位：油门、转向和开火。训练入口会根据当前
    选中的 RL 席位设置 ``action_slots``，因此单车训练只采样 3 维动作。
    """

    metadata = {"render_modes": []}

    def __init__(self, config: dict[str, Any] | None = None) -> None:
        super().__init__()
        self.config = _merge(DEFAULT_CONFIG, config or {})
        obs_config = ObservationConfig(**_known_kwargs(ObservationConfig, self.config["observation"]))
        reward_config = RewardConfig(**_known_kwargs(RewardConfig, self.config["reward"]))
        self.observation_builder = _JointObservationBuilder(ObservationBuilder(obs_config))
        self.reward_calculator = RewardCalculator(reward_config)
        self._action_slots = _configured_action_slots(self.config)
        self.action_space = spaces.MultiDiscrete([*ACTION_DIMS] * len(self._action_slots))
        self.observation_space = spaces.Box(
            low=-1.0,
            high=1.0,
            shape=(self.observation_builder.size,),
            dtype=np.float32,
        )
        self._client: RLClient | None = None
        self._states: dict[int, dict[str, Any]] = {}
        self._agent_slots: list[int] = []
        self.training_config: dict[str, Any] = {}
        self._launcher: GameLauncher | None = None
        self._episode_steps = 0
        self._episode_return = 0.0
        self._episode_metrics: EpisodeMetrics | None = None
        self._last_info: dict[str, Any] = {}

    @property
    def agent_slots(self) -> tuple[int, ...]:
        return tuple(self._agent_slots)

    @property
    def last_state(self) -> dict[str, Any] | None:
        return self._reference_state()

    def reset(
        self,
        *,
        seed: int | None = None,
        options: dict[str, Any] | None = None,
    ) -> tuple[np.ndarray, dict[str, Any]]:
        super().reset(seed=seed)
        self._ensure_game()
        previous = self._reference_state()
        previous_match_id = previous.get("match_id")
        if previous:
            self._advance_round(restart=previous.get("phase") != "round_finished", seed=seed)
        self._discover_and_claim(previous_match_id)
        state = self._wait_running()
        if seed is not None and not previous:
            match_id = state.get("match_id")
            self._advance_round(restart=True, seed=seed)
            self._discover_and_claim(match_id)
            state = self._wait_running()
        self._episode_steps = 0
        self._episode_return = 0.0
        self.reward_calculator.reset_episode()
        self._episode_metrics = EpisodeMetrics(
            state,
            self._action_slots,
            self.reward_calculator.config.rapid_reversal_window,
            self.reward_calculator.config.bullet_evasion_window,
        )
        observation = self._build_observation()
        self._last_info = self._build_info(
            state,
            reward=0.0,
            reward_breakdown={},
            reward_by_slot={},
        )
        return observation, self._last_info

    def step(
        self,
        action: np.ndarray | list[int] | tuple[int, ...],
    ) -> tuple[np.ndarray, float, bool, bool, dict[str, Any]]:
        if self._client is None or self._episode_metrics is None:
            raise RuntimeError("环境尚未 reset 或当前没有已认领的 RL 席位。")
        previous = self._reference_state()
        actions = self._decode_joint_action(action)
        current = self._client.advance_step(
            actions,
            timeout=float(self.config["step_timeout"]),
        )
        self._states = {slot: _state_for_slot(current, slot) for slot in self._agent_slots}

        terminated = str(current.get("phase", "")) == "round_finished"
        rewards_by_slot: dict[int, float] = {}
        breakdown_by_slot: dict[int, dict[str, float]] = {}
        for slot in self._agent_slots:
            reward, breakdown = self.reward_calculator.compute(
                _state_for_slot(previous, slot),
                self._states[slot],
                terminated=terminated,
            )
            rewards_by_slot[slot] = reward
            breakdown_by_slot[slot] = breakdown
        reward = self._aggregate_reward(rewards_by_slot)

        self._episode_steps += 1
        self._episode_return += reward
        truncated = not terminated and self._episode_steps >= int(self.config["max_episode_steps"])
        self._episode_metrics.record_step(previous, current, actions)
        for name in {key for breakdown in breakdown_by_slot.values() for key in breakdown}:
            component = self._aggregate_reward({
                slot: breakdown.get(name, 0.0) for slot, breakdown in breakdown_by_slot.items()
            })
            self._episode_metrics.record_rewards({name: component})
        observation = self._build_observation()
        self._last_info = self._build_info(
            current,
            reward=reward,
            reward_breakdown=breakdown_by_slot,
            reward_by_slot=rewards_by_slot,
        )
        if terminated or truncated:
            self._last_info["behavior_metrics"] = self._episode_metrics.finish(current, terminated)
        return observation, float(reward), terminated, truncated, self._last_info

    def render(self) -> None:
        return None

    def close(self) -> None:
        self._close_client()
        if self._launcher is not None:
            self._launcher.stop()
            self._launcher = None

    def _ensure_game(self) -> None:
        if not bool(self.config.get("launch_game", False)):
            return
        if self._launcher is None:
            auto_launch = self.config.get("auto_launch", {})
            if not isinstance(auto_launch, dict):
                auto_launch = {}
            self._launcher = GameLauncher({
                "executable": self.config.get("executable"),
                "game_path": self.config.get("game_path"),
                "headless": self.config.get("headless", True),
                "port": self.config.get("port", 27045),
                "rl_slots": auto_launch.get("rl_slots", self.config.get("rl_slots", [0])),
                "ai_slots": auto_launch.get("ai_slots", self.config.get("ai_slots")),
                "alliances": auto_launch.get("alliances", self.config.get("alliances")),
                "health": self.config.get("health", 3),
                "rounds": 1,
                "random_maze": self.config.get("random_maze", True),
                "map_density": self.config.get("map_density", 1),
                "team_damage": self.config.get("team_damage", True),
                "time_scale": auto_launch.get("time_scale", 1.0),
                "parallel_games": self.config.get("parallel_games", 1),
                "log_dir": self.config.get("log_dir", "logs/godot"),
            })
            self._launcher.start()
        elif self._launcher.process is not None and self._launcher.process.poll() is not None:
            raise RuntimeError("Godot 训练进程已经退出，请查看 logs/godot 中的日志。")

    def _discover_and_claim(self, previous_match_id: str | None = None) -> None:
        self._close_client()
        timeout = float(self.config["connect_timeout"])
        deadline = time.monotonic() + timeout
        reference_slot = self._action_slots[0]
        client = RLClient(
            host=str(self.config.get("host", "127.0.0.1")),
            port=int(self.config.get("port", 27045)),
            connect_timeout=timeout,
        )
        self._client = client
        try:
            client.wait_for_training_match(timeout, previous_match_id)
            self.training_config = client.training_config.copy()
            client.wait_for_slot(reference_slot, timeout=max(0.1, deadline - time.monotonic()))
            self._claim_client(client, reference_slot, deadline)
        except BaseException:
            self._close_client()
            raise
        self._agent_slots = list(self._action_slots)
        self._states = {}

    def _claim_client(self, client: RLClient, slot: int, deadline: float) -> None:
        state_hz = max(1.0, float(self.config.get("state_hz", 60.0)))
        client.set_observation(
            include_frame=bool(self.config.get("include_frame", False)),
            state_hz=state_hz,
            frame_hz=float(self.config.get("frame_hz", 0.0)),
            timeout=max(0.1, deadline - time.monotonic()),
        )
        client.claim(slot, timeout=max(0.1, deadline - time.monotonic()), fixed_step=True)

    def _wait_running(self) -> dict[str, Any]:
        deadline = time.monotonic() + float(self.config["connect_timeout"])
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待强化学习对局进入 running 阶段超时。")
            client = self._client
            assert client is not None
            state = client.wait_observation(timeout=remaining, match_id=client.match_id)
            if state.get("phase") == "running":
                # 固定步模式只推送一次首帧，先消费首帧再等待设置确认。
                target_rounds = int(self.config.get("target_rounds", 0) or 0)
                if target_rounds > 0:
                    client.set_training_target(
                        target_rounds, timeout=max(0.1, deadline - time.monotonic())
                    )
                    state.setdefault("match", {})["target_rounds"] = target_rounds
                self._states = {slot: _state_for_slot(state, slot) for slot in self._agent_slots}
                return state
            if state.get("phase") == "round_finished":
                self._advance_round()
                self._discover_and_claim(state.get("match_id"))

    def _advance_round(self, *, restart: bool = False, seed: int | None = None) -> None:
        client = self._client
        if client is None:
            return
        try:
            client.request_next_round(
                timeout=float(self.config.get("step_timeout", 8.0)), restart=restart, seed=seed
            )
        except (ConnectionError, TimeoutError):
            # 确认包可能随场景切换丢失，重新连接时仍须等到新 match_id。
            pass
        except RLServerError as exc:
            if exc.code not in {"match_mismatch", "match_not_ready", "claim_required"}:
                raise
        finally:
            self._close_client()
            self._states = {}

    def _close_client(self) -> None:
        if self._client is not None:
            self._client.close()
            self._client = None
        self._agent_slots = []

    def _decode_joint_action(
        self,
        action: np.ndarray | list[int] | tuple[int, ...],
    ) -> dict[int, tuple[float, float, bool]]:
        values = np.asarray(action, dtype=np.int64).reshape(-1)
        expected_size = len(self._action_slots) * len(ACTION_DIMS)
        if values.size != expected_size:
            raise ValueError(
                f"动作必须是 MultiDiscrete([3, 5, 2] * {len(self._action_slots)})，"
                f"当前得到 {values.size} 维。"
            )
        throttle_values = (-1.0, 0.0, 1.0)
        steering_values = (-1.0, -0.5, 0.0, 0.5, 1.0)
        result: dict[int, tuple[float, float, bool]] = {}
        for action_index, slot in enumerate(self._action_slots):
            base = action_index * 3
            throttle_index = int(np.clip(values[base], 0, 2))
            steering_index = int(np.clip(values[base + 1], 0, 4))
            fire = bool(int(np.clip(values[base + 2], 0, 1)))
            result[slot] = (
                throttle_values[throttle_index],
                steering_values[steering_index],
                fire,
            )
        return result

    def _aggregate_reward(self, rewards: dict[int, float]) -> float:
        mode = str(self.config.get("reward_mode", "sum")).lower()
        if mode == "mean":
            return sum(rewards.values()) / max(1, len(rewards))
        if mode.startswith("slot:"):
            try:
                slot = int(mode.split(":", 1)[1])
            except ValueError as exc:
                raise ValueError("reward_mode 的 slot 写法应为 slot:<0..3>。") from exc
            return rewards.get(slot, 0.0)
        return sum(rewards.values())

    def _reference_state(self) -> dict[str, Any]:
        return next(iter(self._states.values()), {})

    def _build_observation(self) -> np.ndarray:
        reference = self._reference_state()
        active_slots = _int_list(_match(reference).get("active_slots"))
        return self.observation_builder.build(
            reference,
            self._agent_slots,
            active_slots,
        )

    def _build_info(
        self,
        state: dict[str, Any],
        *,
        reward: float,
        reward_breakdown: dict[int, dict[str, float]],
        reward_by_slot: dict[int, float],
    ) -> dict[str, Any]:
        info = self.observation_builder.info(
            state,
            self._states,
            {
                "episode_steps": self._episode_steps,
                "episode_return": self._episode_return,
                "reward": reward,
                "reward_breakdown": reward_breakdown,
                "reward_by_slot": reward_by_slot,
                "agent_slots": list(self._agent_slots),
                "action_slots": list(self._action_slots),
                "phase": state.get("phase"),
            },
        )
        return info


class _JointObservationBuilder:
    META_FEATURES = SLOT_COUNT * 2 + 1

    def __init__(self, per_agent: ObservationBuilder) -> None:
        self.per_agent = per_agent

    @property
    def size(self) -> int:
        return self.per_agent.size * SLOT_COUNT + self.META_FEATURES

    def build(
        self,
        reference: dict[str, Any],
        controlled_slots: list[int],
        active_slots: list[int],
    ) -> np.ndarray:
        result = np.zeros(self.size, dtype=np.float32)
        cursor = 0
        for slot in range(SLOT_COUNT):
            state = _state_for_slot(reference, slot)
            result[cursor : cursor + self.per_agent.size] = self.per_agent.build(state)
            cursor += self.per_agent.size
        for slot in range(SLOT_COUNT):
            result[cursor] = 1.0 if slot in active_slots else 0.0
            cursor += 1
        for slot in range(SLOT_COUNT):
            result[cursor] = 1.0 if slot in controlled_slots else 0.0
            cursor += 1
        result[cursor] = len(controlled_slots) / float(SLOT_COUNT)
        return np.clip(result, -1.0, 1.0).astype(np.float32, copy=False)

    def info(
        self,
        reference: dict[str, Any],
        states: dict[int, dict[str, Any]],
        extra: dict[str, Any],
    ) -> dict[str, Any]:
        result = dict(extra)
        if self.per_agent.config.include_raw_state:
            result["raw_state"] = reference
            result["raw_states_by_slot"] = {
                str(slot): _state_for_slot(state, slot)
                for slot, state in states.items()
            }
        return result


def _state_for_slot(state: dict[str, Any] | None, slot: int) -> dict[str, Any]:
    if not state:
        return {}
    result = dict(state)
    result["self_slot"] = slot
    return result


def _match(state: dict[str, Any]) -> dict[str, Any]:
    value = state.get("match")
    return value if isinstance(value, dict) else {}


def _int_list(value: Any) -> list[int]:
    if not isinstance(value, list):
        return []
    result: list[int] = []
    for item in value:
        try:
            result.append(int(item))
        except (TypeError, ValueError):
            continue
    return result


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


def _configured_action_slots(config: dict[str, Any]) -> list[int]:
    raw_value = config.get("action_slots")
    if raw_value is None:
        raw_value = config.get("slots", "auto")

    if raw_value is None or raw_value == "auto":
        max_agents = _max_agents(config)
        return list(range(max_agents))
    if isinstance(raw_value, str):
        raw_value = [item.strip() for item in raw_value.split(",") if item.strip()]
    if not isinstance(raw_value, (list, tuple)):
        raise ValueError("action_slots 必须是 0..3 的整数列表。")

    try:
        slots = sorted(set(int(item) for item in raw_value))
    except (TypeError, ValueError) as exc:
        raise ValueError("action_slots 必须是 0..3 的整数列表。") from exc
    if not slots or any(slot < 0 or slot >= SLOT_COUNT for slot in slots):
        raise ValueError("action_slots 必须包含 0..3 范围内的至少一个席位。")
    if len(slots) > _max_agents(config):
        raise ValueError("action_slots 数量不能超过 max_agents。")
    return slots


def _max_agents(config: dict[str, Any]) -> int:
    try:
        value = int(config.get("max_agents", SLOT_COUNT))
    except (TypeError, ValueError) as exc:
        raise ValueError("max_agents 必须是 1..4 的整数。") from exc
    if value < 1 or value > SLOT_COUNT:
        raise ValueError("max_agents 必须是 1..4 的整数。")
    return value
