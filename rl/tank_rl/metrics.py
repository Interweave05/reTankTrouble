"""采集对局行为指标和跨并行环境汇总所需的原始计数。"""

from __future__ import annotations

import math
from collections import Counter
from dataclasses import dataclass
from typing import Any, Iterable

from .geometry import Point, as_point, as_walls, line_of_sight, point_distance, projectile_path_prediction


BUILT_IN_AI = 1
RL_CONTROL = 7


@dataclass
class _Threat:
    position: Point
    velocity: Point
    horizon: float
    bounces: int
    target: Point
    radius: float
    projectile_radius: float
    deadline: int


class EpisodeMetrics:
    def __init__(
        self,
        state: dict[str, Any],
        slots: tuple[int, ...],
        reversal_window: float,
        evasion_window: float,
    ) -> None:
        self.slots = slots
        self.reversal_window = reversal_window
        self.evasion_window = evasion_window
        self.start_tick = int(state["physics_tick"])
        self.hz = max(1, int(state["physics_hz"]))
        self.walls = as_walls(state["world"].get("walls"))
        self.wall_width = float(state["world"].get("wall_width", 6.0))
        tanks = state["tanks"]
        self.alliance = tanks[slots[0]]["alliance"]
        opponents = [
            tank for tank in tanks
            if tank["active"] and tank["alliance"] != self.alliance
        ]
        # 固定步模式下，未接管的 RL 席位实际由内置 AI 驾驶。
        self.ai_match = bool(opponents) and all(
            tank["control_mode"] in (BUILT_IN_AI, RL_CONTROL) for tank in opponents
        )
        self.hostile_slots = {tank["slot"] for tank in opponents}
        self.counts: Counter[str] = Counter()
        self.initial_stats = {
            item["slot"]: item["values"] for item in state["match"]["statistics"]
        }
        self.wall_duration_available = all(
            "wall_blocked_seconds" in self.initial_stats[slot] for slot in slots
        )
        self.last_hit_id = max((event["id"] for event in state["match"]["combat_events"]), default=0)
        self.seen_enemy: set[int] = set()
        self.drive_history: dict[int, tuple[float, float, float]] = {}
        self.threats: dict[tuple[int, int], _Threat] = {}
        self.resolved_threats: dict[tuple[int, int], bool] = {}
        self.exact_hits = bool(state["match"].get("combat_projectile_ids"))
        self._record_visibility(tanks, self.start_tick)
        self.search_slots = set(slots) - self.seen_enemy
        self.counts["active_search_samples"] = len(self.search_slots)
        self.active_discoveries: set[int] = set()

    def record_rewards(self, breakdown: dict[str, float]) -> None:
        for name, value in breakdown.items():
            self.counts[f"reward_sum/{name}"] += value
            self.counts[f"reward_triggers/{name}"] += int(abs(value) > 1e-12)

    def record_step(
        self,
        previous: dict[str, Any],
        current: dict[str, Any],
        actions: dict[int, tuple[float, float, bool]],
    ) -> None:
        previous_tick = int(previous["physics_tick"])
        tick = int(current["physics_tick"])
        if tick <= previous_tick:
            return
        previous_tanks = previous["tanks"]
        tanks = current["tanks"]

        for slot in self.slots:
            if not previous_tanks[slot]["alive"]:
                continue
            throttle, _, fire = actions[slot]
            self.counts["alive_steps"] += 1
            self.counts["fire_commands"] += int(fire)
            self.counts["reverse_steps"] += int(throttle < 0.0)
            seconds = (tick - previous_tick) / self.hz
            before = previous_tanks[slot]
            after = tanks[slot]
            distance = point_distance(as_point(before["position"]), as_point(after["position"]))
            moving = distance / seconds >= 5.0
            angle = float(after["rotation"]) - float(before["rotation"])
            turning = abs(math.atan2(math.sin(angle), math.cos(angle))) / seconds >= 0.1
            self.counts["alive_seconds"] += seconds
            self.counts["stationary_seconds"] += seconds * int(not moving)
            self.counts["moving_turning_seconds"] += seconds * int(moving and turning)
            if self.wall_duration_available:
                self.counts["wall_duration_sample_seconds"] += seconds
            if slot in self.search_slots and slot not in self.active_discoveries and distance > 0.25:
                old_position = as_point(before["position"])
                position = as_point(after["position"])
                if any(
                    tanks[enemy]["alive"]
                    and line_of_sight(position, as_point(tanks[enemy]["position"]), self.walls)
                    and not line_of_sight(old_position, as_point(tanks[enemy]["position"]), self.walls)
                    for enemy in self.hostile_slots
                ):
                    self.active_discoveries.add(slot)
                    self.counts["active_enemy_discoveries"] += 1
                    self.counts["active_discovery_seconds"] += (tick - self.start_tick) / self.hz
            if throttle:
                self._record_drive(slot, throttle, previous_tick / self.hz, tick / self.hz)

        self._record_visibility(tanks, tick)
        hit_events = current["match"]["combat_events"]
        for event in hit_events:
            if event["id"] <= self.last_hit_id:
                continue
            shooter = event["shooter_slot"]
            target = event["target_slot"]
            if shooter in self.slots and target in self.hostile_slots:
                self.counts["enemy_hits"] += 1
                self.counts["enemy_damage"] += min(event["damage"], event["target_health_before"])
                self.counts["enemy_kills"] += int(event["lethal"])
            if self.exact_hits and shooter in self.hostile_slots and target in self.slots:
                key = (target, event["projectile_id"])
                if key not in self.resolved_threats:
                    self.counts["evasion_samples"] += 1
                elif self.resolved_threats[key]:
                    self.counts["dodges"] -= 1
                self.resolved_threats[key] = False
                self.threats.pop(key, None)
        if hit_events:
            self.last_hit_id = hit_events[-1]["id"]
        if self.exact_hits:
            self._record_threats(tanks, current["projectiles"], tick)

    def finish(self, state: dict[str, Any], terminated: bool) -> dict[str, float]:
        match = state["match"]
        if self.ai_match:
            self.counts["ai_rounds"] = 1
            self.counts["ai_wins"] = int(terminated and match["living_alliances"] == [self.alliance])
            self.counts["ai_timeouts"] = int(not terminated)

        stats = {item["slot"]: item["values"] for item in match["statistics"]}
        for slot in self.slots:
            for key in ("shots_fired", "wall_contacts", "wall_blocked_distance", "wall_blocked_seconds"):
                self.counts[key] += max(0, stats[slot].get(key, 0) - self.initial_stats[slot].get(key, 0))

        if self.wall_duration_available:
            self.counts["wall_duration_episodes"] = 1

        shots = self.counts["shots_fired"]
        if terminated:
            in_flight = sum(stats[slot].get("unresolved_shots", 0) for slot in self.slots)
        else:
            in_flight = sum(shot["shooter_slot"] in self.slots for shot in state["projectiles"])
        self.counts["blocked_fire"] = max(0, self.counts["fire_commands"] - shots)
        self.counts["invalid_fire"] = (
            self.counts["blocked_fire"] + max(0, shots - self.counts["enemy_hits"] - in_flight)
        )
        if all("wall_contacts" in stats[slot] for slot in self.slots):
            self.counts["wall_sample_steps"] = self.counts["alive_steps"]
        return dict(self.counts)

    def _record_visibility(self, tanks: list[dict[str, Any]], tick: int) -> None:
        for slot in self.slots:
            if slot in self.seen_enemy or not tanks[slot]["alive"]:
                continue
            position = as_point(tanks[slot]["position"])
            if any(
                tanks[enemy]["alive"] and line_of_sight(position, as_point(tanks[enemy]["position"]), self.walls)
                for enemy in self.hostile_slots
            ):
                self.seen_enemy.add(slot)
                self.counts["enemy_discoveries"] += 1
                self.counts["enemy_discovery_seconds"] += (tick - self.start_tick) / self.hz

    def _record_drive(self, slot: int, throttle: float, started: float, ended: float) -> None:
        previous, direction_started, last_drive = self.drive_history.get(slot, (throttle, started, started))
        recently_drove = started - last_drive < self.reversal_window
        changed = throttle != previous
        if changed and recently_drove and last_drive - direction_started < self.reversal_window:
            self.counts["rapid_reversals"] += 1
        if changed or not recently_drove:
            direction_started = started
        self.drive_history[slot] = (throttle, direction_started, ended)

    def _record_threats(
        self, tanks: list[dict[str, Any]], projectiles: list[dict[str, Any]], tick: int
    ) -> None:
        hostile = {
            shot["instance_id"]: shot for shot in projectiles if shot["shooter_slot"] in self.hostile_slots
        }
        for key, threat in list(self.threats.items()):
            slot, projectile_id = key
            tank = tanks[slot]
            if projectile_id not in hostile or not tank["alive"]:
                # 例如弹丸先被别的车拦下，或终局清除了弹丸。
                del self.threats[key]
            elif tick >= threat.deadline:
                position = as_point(tank["position"])
                distance, _, _ = projectile_path_prediction(
                    threat.position, threat.velocity, threat.horizon, position, self.walls, threat.bounces,
                    wall_width=self.wall_width, projectile_radius=threat.projectile_radius,
                )
                dodged = distance > threat.radius and point_distance(threat.target, position) > 0.25
                self.counts["evasion_samples"] += 1
                self.counts["dodges"] += int(dodged)
                self.resolved_threats[key] = dodged
                del self.threats[key]

        for slot in self.slots:
            tank = tanks[slot]
            if not tank["alive"]:
                continue
            target = as_point(tank["position"])
            hull_radius = min(as_point(tank["motion"]["collision_size"])) * 0.5
            for projectile_id, shot in hostile.items():
                key = (slot, projectile_id)
                if key in self.threats or key in self.resolved_threats:
                    continue
                position = as_point(shot["position"])
                velocity = as_point(shot["velocity"])
                radius = hull_radius + shot["radius"]
                horizon = min(self.evasion_window, shot["remaining_life"])
                if point_distance(position, target) > math.hypot(*velocity) * horizon + radius:
                    continue
                distance, seconds, incoming = projectile_path_prediction(
                    position, velocity, horizon, target, self.walls, shot["bounces_left"],
                    wall_width=self.wall_width, projectile_radius=shot["radius"],
                )
                if incoming and distance <= radius:
                    self.threats[key] = _Threat(
                        position, velocity, horizon, shot["bounces_left"], target, radius, shot["radius"],
                        tick + max(1, math.ceil(seconds * self.hz)),
                    )


def summarize_metrics(episodes: Iterable[dict[str, float]]) -> dict[str, float]:
    totals: Counter[str] = Counter()
    count = 0
    for episode in episodes:
        totals.update(episode)
        count += 1
    if not count:
        return {}

    result = {
        "episodes": count,
        "ai_rounds": totals["ai_rounds"],
        "ai_timeouts": totals["ai_timeouts"],
        "shots_fired": totals["shots_fired"],
        "enemy_damage_per_episode": totals["enemy_damage"] / count,
        "enemy_kills_per_episode": totals["enemy_kills"] / count,
        "enemy_discoveries": totals["enemy_discoveries"],
        "evasion_samples": totals["evasion_samples"],
        "invalid_fire_per_episode": totals["invalid_fire"] / count,
        "blocked_fire_per_episode": totals["blocked_fire"] / count,
        "rapid_reversals_per_episode": totals["rapid_reversals"] / count,
        "stationary_seconds_per_episode": totals["stationary_seconds"] / count,
        "active_search_samples": totals["active_search_samples"],
        "active_enemy_discoveries": totals["active_enemy_discoveries"],
    }
    for name, numerator, denominator, scale in (
        ("win_rate_vs_ai", "ai_wins", "ai_rounds", 1),
        ("hit_rate", "enemy_hits", "shots_fired", 1),
        ("wall_contacts_per_100_steps", "wall_contacts", "wall_sample_steps", 100),
        ("wall_blocked_seconds_per_episode", "wall_blocked_seconds", "wall_duration_episodes", 1),
        ("wall_blocked_time_ratio", "wall_blocked_seconds", "wall_duration_sample_seconds", 1),
        ("wall_blocked_distance_per_episode", "wall_blocked_distance", "wall_duration_episodes", 1),
        ("first_enemy_seen_seconds", "enemy_discovery_seconds", "enemy_discoveries", 1),
        ("bullet_evasion_rate", "dodges", "evasion_samples", 1),
        ("reverse_action_ratio", "reverse_steps", "alive_steps", 1),
        ("stationary_time_ratio", "stationary_seconds", "alive_seconds", 1),
        ("moving_turning_time_ratio", "moving_turning_seconds", "alive_seconds", 1),
        ("active_discovery_rate", "active_enemy_discoveries", "active_search_samples", 1),
        ("active_enemy_seen_seconds", "active_discovery_seconds", "active_enemy_discoveries", 1),
    ):
        if totals[denominator]:
            result[name] = totals[numerator] * scale / totals[denominator]
    for key, value in totals.items():
        if key.startswith(("reward_sum/", "reward_triggers/")):
            result[key] = value / count
    return result
