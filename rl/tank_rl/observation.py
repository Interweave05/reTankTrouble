"""把游戏服务端的完整事实状态编码成固定长度向量。"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Any, Iterable

import numpy as np

from .geometry import as_walls, line_of_sight, projectile_path_prediction


@dataclass(frozen=True)
class ObservationConfig:
    grid_size: int = 48
    max_projectiles: int = 10
    include_raw_state: bool = True
    bullet_threat_radius: float = 72.0


class ObservationBuilder:
    """无 CNN 依赖的紧凑观测编码器。

    观测由静态墙体栅格、己方状态、四辆坦克的相对状态、最近弹丸和
    比赛摘要组成。所有数值都归一化到大致 ``[-1, 1]``，方便 MLP 训练。
    """

    SELF_FEATURES = 16
    TANK_FEATURES = 17
    PROJECTILE_FEATURES = 13
    MATCH_FEATURES = 12

    def __init__(self, config: ObservationConfig | None = None) -> None:
        self.config = config or ObservationConfig()
        if self.config.grid_size < 8:
            raise ValueError("grid_size 至少为 8。")
        if self.config.max_projectiles < 1:
            raise ValueError("max_projectiles 至少为 1。")
        self._map_key: tuple[Any, ...] | None = None
        self._map_grid: np.ndarray | None = None

    @property
    def size(self) -> int:
        return (
            self.config.grid_size * self.config.grid_size
            + self.SELF_FEATURES
            + 4 * self.TANK_FEATURES
            + self.config.max_projectiles * self.PROJECTILE_FEATURES
            + self.MATCH_FEATURES
        )

    def build(self, state: dict[str, Any]) -> np.ndarray:
        world = _dict(state.get("world"))
        match = _dict(state.get("match"))
        tanks = _list_dicts(state.get("tanks"))
        self_slot = int(state.get("self_slot", 0))
        self_tank = tanks[self_slot] if 0 <= self_slot < len(tanks) else {}
        width = max(1.0, _number(world.get("width"), 1.0))
        height = max(1.0, _number(world.get("height"), 1.0))
        vehicle = _dict(world.get("vehicle"))
        projectile_profile = _dict(world.get("projectile"))
        max_speed = max(1.0, _number(vehicle.get("max_speed"), 155.0))
        max_projectile_speed = max(1.0, _number(projectile_profile.get("speed"), 420.0))
        projectile_lifetime = max(0.01, _number(projectile_profile.get("lifetime"), 3.0))
        wall_width = _number(world.get("wall_width"), 6.0)
        projectile_radius = _number(projectile_profile.get("collision_radius"), 3.0)
        max_bounces = max(1.0, _number(projectile_profile.get("max_bounces"), 2.0))
        threat_radius = max(1.0, float(self.config.bullet_threat_radius))
        ammo_per_tank = max(1.0, _number(match.get("ammo_per_tank")))
        walls = as_walls(world.get("walls"))
        map_diagonal = max(1.0, math.hypot(width, height))

        result = np.zeros(self.size, dtype=np.float32)
        cursor = 0
        map_grid = self._build_map(world)
        map_size = self.config.grid_size * self.config.grid_size
        result[cursor : cursor + map_size] = map_grid.reshape(-1)
        cursor += map_size

        self_position = _vector(self_tank.get("position"))
        self_rotation = _number(self_tank.get("rotation"))
        self_alliance = int(self_tank.get("alliance", -1))
        origin = _vector(world.get("origin"))
        self_values = [
            _clip((self_position[0] - origin[0]) / width),
            _clip((self_position[1] - origin[1]) / height),
            math.sin(self_rotation),
            math.cos(self_rotation),
            _clip(_number(_vector(self_tank.get("velocity"))[0]) / max_speed),
            _clip(_number(_vector(self_tank.get("velocity"))[1]) / max_speed),
            _health_ratio(self_tank),
            _cooldown_ratio(self_tank, vehicle),
            _bool(self_tank.get("alive")),
            _bool(self_tank.get("active")),
            _clip(_number(_dict(self_tank.get("drive_command")).get("throttle"))),
            _clip(_number(_dict(self_tank.get("drive_command")).get("steering"))),
            *[_alliance_onehot(self_alliance, index) for index in range(4)],
        ]
        result[cursor : cursor + self.SELF_FEATURES] = _fit(self_values, self.SELF_FEATURES)
        cursor += self.SELF_FEATURES

        for slot in range(4):
            tank = tanks[slot] if slot < len(tanks) else {}
            position = _vector(tank.get("position"))
            velocity = _vector(tank.get("velocity"))
            rotation = _number(tank.get("rotation"))
            alliance = int(tank.get("alliance", -1))
            is_enemy = bool(
                _bool(tank.get("active"))
                and _bool(tank.get("alive"))
                and self_alliance >= 0
                and alliance >= 0
                and alliance != self_alliance
            )
            distance = math.hypot(position[0] - self_position[0], position[1] - self_position[1])
            visible = is_enemy and line_of_sight(self_position, position, walls)
            values = [
                _bool(tank.get("active")),
                _bool(tank.get("alive")),
                float(alliance >= 0 and alliance == self_alliance),
                _clip((position[0] - self_position[0]) / width),
                _clip((position[1] - self_position[1]) / height),
                _clip(velocity[0] / max_speed),
                _clip(velocity[1] / max_speed),
                math.sin(rotation - self_rotation),
                math.cos(rotation - self_rotation),
                _health_ratio(tank),
                _cooldown_ratio(tank, vehicle),
                float(slot == self_slot),
                float(is_enemy),
                _clip(distance / map_diagonal),
                float(visible),
                _clip(_number(tank.get("ammo_remaining")) / ammo_per_tank),
                _bool(tank.get("can_fire")),
            ]
            result[cursor : cursor + self.TANK_FEATURES] = _fit(values, self.TANK_FEATURES)
            cursor += self.TANK_FEATURES

        projectile_candidates: list[dict[str, Any]] = []
        for projectile in _list_dicts(state.get("projectiles")):
            position = _vector(projectile.get("position"))
            velocity = _vector(projectile.get("velocity"))
            closest_distance, time_to_closest, incoming = projectile_path_prediction(
                position,
                velocity,
                _number(projectile.get("remaining_life")),
                self_position,
                walls,
                int(_number(projectile.get("bounces_left"))),
                wall_width=wall_width,
                projectile_radius=_number(projectile.get("radius"), projectile_radius),
            )
            projectile_candidates.append(
                {
                    "projectile": projectile,
                    "position": position,
                    "velocity": velocity,
                    "closest_distance": closest_distance,
                    "time_to_closest": time_to_closest,
                    "incoming": incoming,
                }
            )
        projectile_candidates.sort(
            key=lambda item: (
                not bool(item["incoming"]),
                float(item["time_to_closest"]),
                float(item["closest_distance"]),
            )
        )

        for index in range(self.config.max_projectiles):
            candidate = projectile_candidates[index] if index < len(projectile_candidates) else None
            projectile = candidate["projectile"] if candidate is not None else {}
            position = candidate["position"] if candidate is not None else (0.0, 0.0)
            velocity = candidate["velocity"] if candidate is not None else (0.0, 0.0)
            closest_distance = float(candidate["closest_distance"]) if candidate is not None else threat_radius
            time_to_closest = float(candidate["time_to_closest"]) if candidate is not None else 0.0
            incoming = bool(candidate["incoming"]) if candidate is not None else False
            shooter_slot = int(projectile.get("shooter_slot", -1))
            shooter = tanks[shooter_slot] if 0 <= shooter_slot < len(tanks) else {}
            danger = max(0.0, 1.0 - closest_distance / threat_radius) if incoming else 0.0
            values = [
                float(candidate is not None),
                _clip((position[0] - self_position[0]) / width),
                _clip((position[1] - self_position[1]) / height),
                _clip(velocity[0] / max_projectile_speed),
                _clip(velocity[1] / max_projectile_speed),
                _clip(_number(projectile.get("remaining_life")) / projectile_lifetime),
                _clip(_number(projectile.get("bounces_left")) / max_bounces),
                float(shooter_slot == self_slot),
                float(int(shooter.get("alliance", -1)) == self_alliance and self_alliance >= 0),
                _clip(closest_distance / threat_radius),
                _clip(time_to_closest / projectile_lifetime),
                float(incoming),
                _clip(danger),
            ]
            result[cursor : cursor + self.PROJECTILE_FEATURES] = _fit(
                values, self.PROJECTILE_FEATURES
            )
            cursor += self.PROJECTILE_FEATURES

        scores = _score_map(match)
        self_score = scores.get(self_alliance, 0)
        opponent_scores = [value for key, value in scores.items() if key != self_alliance]
        max_opponent_score = max(opponent_scores, default=0)
        living_alliances = set(int(item) for item in _as_list(match.get("living_alliances")) if _is_int_like(item))
        self_alive = _bool(self_tank.get("alive"))
        enemy_alive = sum(
            1
            for tank in tanks
            if _bool(tank.get("alive"))
            and int(tank.get("alliance", -1)) != self_alliance
        )
        match_values = [
            _clip(_number(match.get("round")) / max(1.0, _number(match.get("rounds"), 1.0))),
            float(_bool(match.get("series_active"))),
            float(_bool(match.get("team_damage"))),
            _clip(self_score / max(1.0, _number(match.get("rounds"), 1.0))),
            _clip(max_opponent_score / max(1.0, _number(match.get("rounds"), 1.0))),
            _clip(len(living_alliances) / 4.0),
            float(self_alive),
            _clip(enemy_alive / 3.0),
            float(_bool(match.get("round_finished"))),
            float(bool(match.get("controls_blocked")) or str(state.get("phase")) == "paused"),
            _clip(_number(match.get("round_countdown_remaining")) / 3.0),
            _clip(_number(match.get("projectile_count")) / (4.0 * ammo_per_tank)),
        ]
        result[cursor : cursor + self.MATCH_FEATURES] = _fit(match_values, self.MATCH_FEATURES)
        return np.clip(result, -1.0, 1.0).astype(np.float32, copy=False)

    def info(self, state: dict[str, Any], extra: dict[str, Any] | None = None) -> dict[str, Any]:
        result: dict[str, Any] = {}
        if self.config.include_raw_state:
            result["raw_state"] = state
        if extra:
            result.update(extra)
        return result

    def _build_map(self, world: dict[str, Any]) -> np.ndarray:
        walls = tuple(
            tuple(float(_number(item)) for item in wall[:4])
            for wall in _as_list(world.get("walls"))
            if isinstance(wall, (list, tuple)) and len(wall) >= 4
        )
        key = (
            _number(world.get("origin", [0, 0])[0]),
            _number(world.get("origin", [0, 0])[1]),
            _number(world.get("width"), 1.0),
            _number(world.get("height"), 1.0),
            _number(world.get("wall_width"), 1.0),
            walls,
        )
        if self._map_key == key and self._map_grid is not None:
            return self._map_grid

        grid_size = self.config.grid_size
        width = max(1.0, _number(world.get("width"), 1.0))
        height = max(1.0, _number(world.get("height"), 1.0))
        origin = _vector(world.get("origin"))
        cell_w = width / grid_size
        cell_h = height / grid_size
        grid = np.zeros((grid_size, grid_size), dtype=np.float32)
        radius = max(0, int(round(_number(world.get("wall_width"), 1.0) / max(cell_w, cell_h))))
        for x1, y1, x2, y2 in walls:
            length = math.hypot(x2 - x1, y2 - y1)
            sample_count = max(2, int(math.ceil(length / max(1.0, min(cell_w, cell_h) * 0.35))))
            for t in np.linspace(0.0, 1.0, sample_count):
                gx = int(math.floor((x1 + (x2 - x1) * float(t) - origin[0]) / cell_w))
                gy = int(math.floor((y1 + (y2 - y1) * float(t) - origin[1]) / cell_h))
                # 右、下外墙中心线恰好落在最后一个栅格的外沿。
                if gx == grid_size:
                    gx -= 1
                if gy == grid_size:
                    gy -= 1
                x0, x1i = max(0, gx - radius), min(grid_size, gx + radius + 1)
                y0, y1i = max(0, gy - radius), min(grid_size, gy + radius + 1)
                if x0 < x1i and y0 < y1i:
                    grid[y0:y1i, x0:x1i] = 1.0
        self._map_key = key
        self._map_grid = grid
        return grid


def _dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _list_dicts(value: Any) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        return []
    return [item for item in value if isinstance(item, dict)]


def _as_list(value: Any) -> list[Any]:
    return value if isinstance(value, list) else []


def _vector(value: Any) -> tuple[float, float]:
    if isinstance(value, (list, tuple)) and len(value) >= 2:
        return (_number(value[0]), _number(value[1]))
    return (0.0, 0.0)


def _number(value: Any, default: float = 0.0) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError):
        return default
    return result if math.isfinite(result) else default


def _bool(value: Any) -> float:
    return 1.0 if bool(value) else 0.0


def _clip(value: float) -> float:
    return float(max(-1.0, min(1.0, value)))


def _fit(values: Iterable[float], size: int) -> np.ndarray:
    output = np.zeros(size, dtype=np.float32)
    items = list(values)
    output[: min(size, len(items))] = np.asarray(items[:size], dtype=np.float32)
    return output


def _health_ratio(tank: dict[str, Any]) -> float:
    max_health = max(1.0, _number(tank.get("max_health"), 1.0))
    return _clip(_number(tank.get("health")) / max_health)


def _cooldown_ratio(tank: dict[str, Any], vehicle: dict[str, Any]) -> float:
    cooldown = max(0.01, _number(vehicle.get("fire_cooldown"), 0.35))
    return _clip(_number(tank.get("fire_cooldown")) / cooldown)


def _alliance_onehot(alliance: int, index: int) -> float:
    return 1.0 if alliance == index else 0.0


def _score_map(match: dict[str, Any]) -> dict[int, float]:
    result: dict[int, float] = {}
    for item in _as_list(match.get("scores")):
        if not isinstance(item, dict):
            continue
        try:
            result[int(item.get("alliance", -1))] = _number(item.get("score"))
        except (TypeError, ValueError):
            continue
    return result


def _is_int_like(value: Any) -> bool:
    try:
        int(value)
    except (TypeError, ValueError):
        return False
    return True
