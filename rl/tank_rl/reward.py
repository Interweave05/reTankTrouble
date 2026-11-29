# 训练项目自己的奖励函数。游戏服务端不参与奖励计算。

from __future__ import annotations

import math
from collections import deque
from dataclasses import dataclass
from typing import Any

from .geometry import (
    Point,
    Wall,
    as_point,
    as_walls,
    line_of_sight,
    point_distance,
    projectile_path_prediction,
    wall_distance,
)


SEARCH_CELL_SIZE = 32.0
SEARCH_ENGAGEMENT_DISTANCE = 180.0
SEARCH_STALL_DISTANCE = 12.0
SEARCH_STALL_GRACE = 0.75
SEARCH_DANGER_THRESHOLD = 0.25


@dataclass(frozen=True)
class RewardConfig:
    # 命中归因后的伤害奖励，避免把队友伤害或反弹自伤当成进攻收益。
    enemy_damage: float = 0.45
    enemy_kill: float = 3.0
    ally_damage: float = -0.25
    self_damage: float = -0.35
    damage_taken: float = -0.30
    death: float = -3.0

    # 搜索敌人：使用栅格可通行路径距离的连续势能，并在首次获得视线时给少量奖励。
    enemy_approach: float = 0.85
    enemy_approach_clip: float = 0.08
    enemy_visibility: float = 0.12
    search_exploration: float = 0.025
    search_stall: float = -0.06
    navigation_grid_size: int = 48
    navigation_clearance: float = 15.0

    # 躲避弹丸：对当前威胁施加轻惩罚，对主动降低威胁和成功脱离近失弹给予奖励。
    bullet_avoidance: float = 0.90
    bullet_danger: float = -0.06
    bullet_evaded: float = 0.35
    bullet_threat_radius: float = 72.0
    bullet_evasion_window: float = 0.75

    round_win: float = 5.0
    round_loss: float = -2.0
    round_draw: float = -0.25
    fire: float = -0.04
    blocked_fire: float = -0.02
    # 反弹本身不是战术成果。保持为 0，避免策略通过反复打墙刷奖励。
    wall_bounce: float = 0.0
    movement: float = 0.0
    rapid_reversal: float = -0.025
    rapid_reversal_window: float = 0.25
    wall_contact: float = -0.035
    wall_avoidance: float = 0.02
    wall_lookahead: float = 64.0
    time: float = -0.0002

    def __post_init__(self) -> None:
        if self.wall_bounce > 0.0:
            raise ValueError("wall_bounce 不能为正数，否则会鼓励无效的墙面反弹。")
        if not (
            math.isfinite(self.search_exploration) and self.search_exploration >= 0.0
            and math.isfinite(self.search_stall) and self.search_stall <= 0.0
        ):
            raise ValueError("search_exploration 必须为有限非负数，search_stall 必须为有限非正数。")
        if self.rapid_reversal > 0.0 or self.rapid_reversal_window < 0.0:
            raise ValueError("rapid_reversal 必须小于等于 0，rapid_reversal_window 必须大于等于 0。")
        if self.wall_contact > 0.0:
            raise ValueError("wall_contact 必须小于等于 0。")
        if not (
            math.isfinite(self.wall_avoidance)
            and self.wall_avoidance >= 0.0
            and math.isfinite(self.wall_lookahead)
            and self.wall_lookahead > 0.0
        ):
            raise ValueError("wall_avoidance 必须为有限非负数，wall_lookahead 必须为有限正数。")


class RewardCalculator:
    # 根据前后两帧事实状态计算训练奖励。

    def __init__(self, config: RewardConfig | None = None) -> None:
        self.config = config or RewardConfig()
        self._navigation_key: tuple[Any, ...] | None = None
        self._navigation_blocked: list[list[bool]] = []
        self._navigation_origin = (0.0, 0.0)
        self._navigation_cell = (1.0, 1.0)
        self._navigation_size = (1, 1)
        self._seen_enemies: set[tuple[Any, ...]] = set()
        self._visited_search_cells: dict[int, set[tuple[int, int]]] = {}
        self._search_motion: dict[int, tuple[Point, float]] = {}
        self._rewarded_evasions: set[tuple[int, int]] = set()
        self._drive_history: dict[int, tuple[int, float, float]] = {}

    def reset_episode(self) -> None:
        """清理当前训练局的发现、躲避和行驶记录。"""
        self._seen_enemies.clear()
        self._visited_search_cells.clear()
        self._search_motion.clear()
        self._rewarded_evasions.clear()
        self._drive_history.clear()

    def compute(
        self,
        previous: dict[str, Any] | None,
        current: dict[str, Any],
        *,
        terminated: bool,
    ) -> tuple[float, dict[str, float]]:
        if not previous:
            return 0.0, {}
        slot = int(current.get('self_slot', 0))
        previous_tanks = _tanks(previous)
        current_tanks = _tanks(current)
        previous_self = previous_tanks[slot] if 0 <= slot < len(previous_tanks) else {}
        current_self = current_tanks[slot] if 0 <= slot < len(current_tanks) else {}
        prev_stats = _stats(previous, slot)
        curr_stats = _stats(current, slot)
        previous_match = _match(previous)
        current_match = _match(current)
        same_round = (
            previous.get('match_id') == current.get('match_id')
            and int(previous_match.get('round', 0)) == int(current_match.get('round', 0))
            and int(previous_match.get('training_round', 0))
            == int(current_match.get('training_round', 0))
        )

        shots = _delta(curr_stats, prev_stats, 'shots_fired') if same_round else 0.0
        blocked_shots = _delta(curr_stats, prev_stats, 'blocked_fire_attempts') if same_round else 0.0
        bounces = _delta(curr_stats, prev_stats, 'wall_bounces') if same_round else 0.0
        moved = _delta(curr_stats, prev_stats, 'movement_distance') if same_round else 0.0
        previous_health = _number(previous_self.get('health'))
        current_health = _number(current_self.get('health'))
        damage_taken = max(0.0, previous_health - current_health)
        deaths = int(_bool(previous_self.get('alive')) and not _bool(current_self.get('alive')))
        reversal = self._rapid_reversal_reward(previous, current, current_self, slot, same_round)
        wall_contact = 0.0
        blocked_distance = 0.0
        if same_round:
            blocked_distance = _delta(curr_stats, prev_stats, 'wall_blocked_distance')
            physics_ticks = _number(current.get('physics_tick')) - _number(previous.get('physics_tick'))
            if blocked_distance > 0.0 and physics_ticks > 0.0:
                physics_hz = max(1.0, _number(current.get('physics_hz'), 60.0))
                max_speed = max(1.0, _number(_dict(current_self.get('motion')).get('max_speed'), 155.0))
                full_speed_distance = max_speed * physics_ticks / physics_hz
                wall_contact = _clip(blocked_distance / full_speed_distance, 0.0, 1.0) * self.config.wall_contact

        damage = _damage_attribution(previous, current, slot, same_round)
        can_search = (
            same_round
            and _bool(current_self.get('alive'))
            and _number(current_self.get('ammo_remaining'), 1.0) > 0.0
        )
        approach = 0.0
        visibility = 0.0
        searching = False
        if can_search:
            approach, visibility, searching = self._search_reward(previous, current, previous_self, slot)

        previous_position = _tank_position(previous_self)
        current_position = _tank_position(current_self)
        wall_avoidance = 0.0
        if can_search and blocked_distance == 0.0 and self.config.wall_avoidance > 0.0:
            wall_avoidance = self._wall_avoidance_reward(
                previous, current, previous_self, current_self, previous_position, current_position, slot,
            )
        current_threats = self._threats_at(current, current_position, slot)
        previous_position_threats = self._threats_at(current, previous_position, slot)
        avoidance = 0.0
        for projectile_id in current_threats.keys() & previous_position_threats.keys():
            if current_threats[projectile_id]['shooter_slot'] == slot:
                continue
            avoidance += (
                previous_position_threats[projectile_id]['danger']
                - current_threats[projectile_id]['danger']
            )
        avoidance = _clip(avoidance, -0.20, 0.20) * self.config.bullet_avoidance
        max_danger = max((item['danger'] for item in current_threats.values()), default=0.0)
        danger_penalty = max_danger * self.config.bullet_danger

        exploration = 0.0
        search_stall = 0.0
        if can_search:
            exploration, search_stall = self._search_activity_reward(
                slot, previous, current, previous_position, current_position,
                searching=searching and max_danger < SEARCH_DANGER_THRESHOLD,
                clear_move=blocked_distance == 0.0,
            )
        else:
            self._search_motion.pop(slot, None)
            if not same_round:
                self._visited_search_cells.pop(slot, None)

        evaded = 0
        if (
            same_round
            and _bool(current_self.get('alive'))
            and damage_taken <= 0.0
            and point_distance(previous_position, current_position) > 0.25
        ):
            previous_threats = self._threats_at(previous, previous_position, slot)
            evadable = {
                projectile_id: threat
                for projectile_id, threat in previous_threats.items()
                if projectile_id not in current_threats
                and threat['shooter_slot'] != slot
                and (slot, projectile_id) not in self._rewarded_evasions
                and threat['danger'] >= 0.25
                and threat['time_to_closest'] <= self.config.bullet_evasion_window
            }
            if evadable:
                projected_threats_after_move = self._threats_at(previous, current_position, slot)
                for projectile_id, threat in evadable.items():
                    projected = projected_threats_after_move.get(projectile_id)
                    if projected is not None and projected['danger'] >= threat['danger'] * 0.5:
                        continue
                    evaded += 1
                    self._rewarded_evasions.add((slot, projectile_id))
                    if evaded == 2:
                        break
        evasion = evaded * self.config.bullet_evaded

        breakdown: dict[str, float] = {
            'enemy_damage': damage['enemy'] * self.config.enemy_damage,
            'enemy_kill': damage['kills'] * self.config.enemy_kill,
            'ally_damage': damage['ally'] * self.config.ally_damage,
            'self_damage': damage['self'] * self.config.self_damage,
            'damage_taken': damage_taken * self.config.damage_taken,
            'death': deaths * self.config.death,
            'enemy_approach': approach,
            'enemy_visibility': visibility,
            'search_exploration': exploration,
            'search_stall': search_stall,
            'bullet_avoidance': avoidance,
            'bullet_danger': danger_penalty,
            'bullet_evaded': evasion,
            'fire': shots * self.config.fire,
            'blocked_fire': blocked_shots * self.config.blocked_fire,
            'wall_bounce': bounces * self.config.wall_bounce,
            'movement': moved * self.config.movement,
            'rapid_reversal': reversal,
            'wall_contact': wall_contact,
            'wall_avoidance': wall_avoidance,
            'time': self.config.time,
        }
        if terminated:
            outcome = _round_outcome(slot, current_tanks, _match(current))
            if outcome == 'win':
                breakdown['round_result'] = self.config.round_win
            elif outcome == 'loss':
                breakdown['round_result'] = self.config.round_loss
            else:
                breakdown['round_result'] = self.config.round_draw
        return float(sum(breakdown.values())), breakdown

    def _search_reward(
        self, previous: dict[str, Any], current: dict[str, Any], previous_self: dict[str, Any], slot: int,
    ) -> tuple[float, float, bool]:
        approach = 0.0
        visibility = 0.0
        previous_enemy, _ = self._nearest_enemy_path(previous, slot)
        current_enemy, current_distance = self._nearest_enemy_path(current, slot)
        if previous_enemy >= 0 and previous_enemy == current_enemy and math.isfinite(current_distance):
            stationary_distance = self._path_distance_to_enemy(current, _tank_position(previous_self), current_enemy)
            if math.isfinite(stationary_distance):
                normalized = (stationary_distance - current_distance) / max(1.0, _map_diagonal(current))
                clip = self.config.enemy_approach_clip
                approach = _clip(normalized, -clip, clip) * self.config.enemy_approach
        round_key = _round_key(current, slot)
        self._seen_enemies.update((*round_key, enemy) for enemy in _visible_enemy_indices(previous, slot))
        visible_enemies = _visible_enemy_indices(current, slot)
        newly_seen = {
            enemy for enemy in visible_enemies
            if (*round_key, enemy) not in self._seen_enemies
        }
        if newly_seen:
            visible_without_move = _visible_enemy_indices(current, slot, start=_tank_position(previous_self))
            if newly_seen - visible_without_move:
                visibility = self.config.enemy_visibility
            self._seen_enemies.update((*round_key, enemy) for enemy in newly_seen)
        if current_enemy < 0:
            return approach, visibility, False
        tanks = _tanks(current)
        position = _tank_position(tanks[slot])
        searching = all(
            point_distance(position, _tank_position(tanks[enemy])) > SEARCH_ENGAGEMENT_DISTANCE
            for enemy in visible_enemies
        )
        return approach, visibility, searching

    def _search_activity_reward(
        self,
        slot: int,
        previous: dict[str, Any],
        current: dict[str, Any],
        previous_position: Point,
        position: Point,
        *,
        searching: bool,
        clear_move: bool,
    ) -> tuple[float, float]:
        visited = self._visited_search_cells.setdefault(slot, set())
        visited.add(_search_cell(previous_position))
        cell = _search_cell(position)
        first_visit = cell not in visited
        visited.add(cell)
        if not searching:
            self._search_motion.pop(slot, None)
            return 0.0, 0.0

        exploration = 0.0
        if first_visit and clear_move and point_distance(previous_position, position) > 0.25:
            exploration = self.config.search_exploration

        anchor, elapsed = self._search_motion.get(slot, (previous_position, 0.0))
        if point_distance(anchor, position) >= SEARCH_STALL_DISTANCE:
            self._search_motion[slot] = (position, 0.0)
            return exploration, 0.0

        hz = max(1.0, _number(current.get('physics_hz'), 60.0))
        ticks = max(0.0, _number(current.get('physics_tick')) - _number(previous.get('physics_tick')))
        next_elapsed = elapsed + ticks / hz
        self._search_motion[slot] = (anchor, next_elapsed)
        stalled_seconds = max(0.0, next_elapsed - SEARCH_STALL_GRACE) - max(0.0, elapsed - SEARCH_STALL_GRACE)
        return exploration, stalled_seconds * self.config.search_stall

    def _wall_avoidance_reward(
        self,
        previous: dict[str, Any],
        current: dict[str, Any],
        previous_tank: dict[str, Any],
        tank: dict[str, Any],
        previous_position: tuple[float, float],
        position: tuple[float, float],
        slot: int,
    ) -> float:
        throttle = _number(_dict(tank.get('drive_command')).get('throttle'))
        if throttle == 0.0:
            return 0.0
        drive_sign = math.copysign(1.0, throttle)
        angle = _number(tank.get('rotation'))
        direction = (drive_sign * math.cos(angle), drive_sign * math.sin(angle))
        travel = (
            (position[0] - previous_position[0]) * direction[0]
            + (position[1] - previous_position[1]) * direction[1]
        )
        if travel <= 0.25:
            return 0.0
        world = _dict(current.get('world'))
        lookahead = self.config.wall_lookahead
        half_wall_width = max(0.0, _number(world.get('wall_width'))) * 0.5
        distance_limit = lookahead + half_wall_width
        contact_limit = min(travel, lookahead) + half_wall_width
        walls = as_walls(world.get('walls'))
        hull = as_point(_dict(tank.get('motion')).get('collision_size'))
        old_angle = _number(previous_tank.get('rotation'))
        old_direction = (drive_sign * math.cos(old_angle), drive_sign * math.sin(old_angle))
        straight = _hull_wall_clearance(position, old_direction, hull, walls, distance_limit)
        after = _hull_wall_clearance(position, direction, hull, walls, distance_limit)
        turn_gain = max(0.0, after - straight)
        if (turn_gain == 0.0 and after >= contact_limit) or _visible_enemy_indices(previous, slot):
            return 0.0
        closure = 0.0
        if after < contact_limit:
            before = _hull_wall_clearance(previous_position, old_direction, hull, walls, contact_limit)
            closure = max(0.0, before - after)
        return self.config.wall_avoidance * _clip((turn_gain - closure) / lookahead, -1.0, 1.0)

    def _rapid_reversal_reward(
        self,
        previous: dict[str, Any],
        current: dict[str, Any],
        tank: dict[str, Any],
        slot: int,
        same_round: bool,
    ) -> float:
        if not same_round or not _bool(tank.get('alive')):
            self._drive_history.pop(slot, None)
            return 0.0
        throttle = _number(_dict(tank.get('drive_command')).get('throttle'))
        if throttle == 0.0:
            return 0.0
        physics_hz = max(1.0, _number(current.get('physics_hz'), 60.0))
        step_started = _number(previous.get('physics_tick')) / physics_hz
        step_ended = _number(current.get('physics_tick')) / physics_hz
        if step_ended <= step_started:
            return 0.0

        direction = 1 if throttle > 0.0 else -1
        previous_direction, direction_started, last_moving_at = self._drive_history.get(
            slot, (direction, step_started, step_started)
        )
        window = self.config.rapid_reversal_window
        recently_moved = step_started - last_moving_at < window
        reversed_direction = direction != previous_direction
        reward = 0.0
        if recently_moved and reversed_direction and last_moving_at - direction_started < window:
            reward = self.config.rapid_reversal
        if reversed_direction or not recently_moved:
            direction_started = step_started
        self._drive_history[slot] = (direction, direction_started, step_ended)
        return reward

    def _nearest_enemy_path(self, state: dict[str, Any], slot: int) -> tuple[int, float]:
        tanks = _tanks(state)
        if slot < 0 or slot >= len(tanks):
            return -1, math.inf
        self_tank = tanks[slot]
        if not _bool(self_tank.get('active')) or not _bool(self_tank.get('alive')):
            return -1, math.inf
        alliance = int(self_tank.get('alliance', -1))
        enemies = [
            (index, tank)
            for index, tank in enumerate(tanks)
            if index != slot
            and _bool(tank.get('active'))
            and _bool(tank.get('alive'))
            and int(tank.get('alliance', -1)) != alliance
        ]
        if not enemies:
            return -1, math.inf
        start = _tank_position(self_tank)
        goals = [_tank_position(tank) for _, tank in enemies]
        path_distance, enemy_index = self._grid_path_distance(state, start, goals)
        if math.isfinite(path_distance) and 0 <= enemy_index < len(enemies):
            return int(enemies[enemy_index][0]), path_distance
        nearest = min(enemies, key=lambda item: point_distance(start, _tank_position(item[1])))
        return int(nearest[0]), point_distance(start, _tank_position(nearest[1]))

    def _path_distance_to_enemy(
        self,
        state: dict[str, Any],
        start: tuple[float, float],
        enemy_slot: int,
    ) -> float:
        tanks = _tanks(state)
        if enemy_slot < 0 or enemy_slot >= len(tanks):
            return math.inf
        enemy = tanks[enemy_slot]
        if not _bool(enemy.get('active')) or not _bool(enemy.get('alive')):
            return math.inf
        goal = _tank_position(enemy)
        path_distance, _ = self._grid_path_distance(state, start, [goal])
        if math.isfinite(path_distance):
            return path_distance
        return point_distance(start, goal)

    def _grid_path_distance(
        self,
        state: dict[str, Any],
        start: tuple[float, float],
        goals: list[tuple[float, float]],
    ) -> tuple[float, int]:
        world = _dict(state.get('world'))
        self._ensure_navigation_grid(world)
        if not self._navigation_blocked:
            return math.inf, -1
        width, height = self._navigation_size
        start_cell = self._nearest_free_cell(self._cell_of(start))
        goal_cells = [self._nearest_free_cell(self._cell_of(goal)) for goal in goals]
        goal_cells = [cell for cell in goal_cells if cell is not None]
        if start_cell is None or not goal_cells:
            return math.inf, -1
        distances = [[-1 for _ in range(width)] for _ in range(height)]
        owners = [[-1 for _ in range(width)] for _ in range(height)]
        queue: deque[tuple[int, int, int]] = deque()
        for goal_index, (gx, gy) in enumerate(goal_cells):
            if distances[gy][gx] < 0:
                distances[gy][gx] = 0
                owners[gy][gx] = goal_index
                queue.append((gx, gy, goal_index))
        directions = (
            (-1, -1), (0, -1), (1, -1),
            (-1, 0),           (1, 0),
            (-1, 1),  (0, 1),  (1, 1),
        )
        while queue:
            gx, gy, goal_index = queue.popleft()
            if (gx, gy) == start_cell:
                cell_x, cell_y = self._navigation_cell
                return float(distances[gy][gx]) * min(cell_x, cell_y), owners[gy][gx]
            distance = distances[gy][gx] + 1
            for dx, dy in directions:
                nx, ny = gx + dx, gy + dy
                if nx < 0 or ny < 0 or nx >= width or ny >= height:
                    continue
                if self._navigation_blocked[ny][nx] or distances[ny][nx] >= 0:
                    continue
                if dx != 0 and dy != 0:
                    if self._navigation_blocked[gy][nx] or self._navigation_blocked[ny][gx]:
                        continue
                distances[ny][nx] = distance
                owners[ny][nx] = goal_index
                queue.append((nx, ny, goal_index))
        return math.inf, -1

    def _ensure_navigation_grid(self, world: dict[str, Any]) -> None:
        walls = as_walls(world.get('walls'))
        key = (
            as_point(world.get('origin')),
            _number(world.get('width'), 1.0),
            _number(world.get('height'), 1.0),
            self.config.navigation_grid_size,
            self.config.navigation_clearance,
            walls,
        )
        if key == self._navigation_key:
            return
        grid_size = max(8, int(self.config.navigation_grid_size))
        width = max(1.0, _number(world.get('width'), 1.0))
        height = max(1.0, _number(world.get('height'), 1.0))
        origin = as_point(world.get('origin'))
        cell_x = width / grid_size
        cell_y = height / grid_size
        blocked = [[False for _ in range(grid_size)] for _ in range(grid_size)]
        radius = max(0, int(math.ceil(self.config.navigation_clearance / max(cell_x, cell_y))))
        for x1, y1, x2, y2 in walls:
            length = math.hypot(x2 - x1, y2 - y1)
            sample_count = max(2, int(math.ceil(length / max(1.0, min(cell_x, cell_y) * 0.35))))
            for step in range(sample_count + 1):
                t = step / sample_count
                gx = int(math.floor((x1 + (x2 - x1) * t - origin[0]) / cell_x))
                gy = int(math.floor((y1 + (y2 - y1) * t - origin[1]) / cell_y))
                for yy in range(max(0, gy - radius), min(grid_size, gy + radius + 1)):
                    for xx in range(max(0, gx - radius), min(grid_size, gx + radius + 1)):
                        blocked[yy][xx] = True
        self._navigation_key = key
        self._navigation_blocked = blocked
        self._navigation_origin = origin
        self._navigation_cell = (cell_x, cell_y)
        self._navigation_size = (grid_size, grid_size)

    def _cell_of(self, point: tuple[float, float]) -> tuple[int, int]:
        width, height = self._navigation_size
        cell_x, cell_y = self._navigation_cell
        gx = int(math.floor((point[0] - self._navigation_origin[0]) / max(1e-6, cell_x)))
        gy = int(math.floor((point[1] - self._navigation_origin[1]) / max(1e-6, cell_y)))
        return max(0, min(width - 1, gx)), max(0, min(height - 1, gy))

    def _nearest_free_cell(self, cell: tuple[int, int]) -> tuple[int, int] | None:
        width, height = self._navigation_size
        gx, gy = cell
        if not self._navigation_blocked[gy][gx]:
            return cell
        for radius in range(1, 5):
            for yy in range(max(0, gy - radius), min(height, gy + radius + 1)):
                for xx in range(max(0, gx - radius), min(width, gx + radius + 1)):
                    if not self._navigation_blocked[yy][xx]:
                        return xx, yy
        return None

    def _threats_at(
        self,
        state: dict[str, Any],
        target: tuple[float, float],
        slot: int,
    ) -> dict[int, dict[str, float]]:
        tanks = _tanks(state)
        self_tank = tanks[slot] if 0 <= slot < len(tanks) else {}
        self_alliance = int(self_tank.get('alliance', -1))
        team_damage = bool(_match(state).get('team_damage', True))
        result: dict[int, dict[str, float]] = {}
        radius = max(1.0, self.config.bullet_threat_radius)
        walls = as_walls(_dict(state.get('world')).get('walls'))
        for projectile in _list_dicts(state.get('projectiles')):
            shooter_slot = int(projectile.get('shooter_slot', -1))
            if shooter_slot == slot and bool(projectile.get('shooter_collision_exempt', False)):
                continue
            if 0 <= shooter_slot < len(tanks):
                shooter_alliance = int(tanks[shooter_slot].get('alliance', -1))
                if shooter_slot != slot and shooter_alliance == self_alliance and not team_damage:
                    continue
            remaining_life = max(0.0, _number(projectile.get('remaining_life')))
            distance, time_to_closest, incoming = projectile_path_prediction(
                as_point(projectile.get('position')),
                as_point(projectile.get('velocity')),
                remaining_life,
                target,
                walls,
                int(projectile.get('bounces_left', 0)),
            )
            if not incoming or distance > radius:
                continue
            urgency = 1.0 - min(1.0, time_to_closest / max(remaining_life, 0.05))
            danger = max(0.0, 1.0 - distance / radius) * (0.5 + 0.5 * urgency)
            if danger <= 0.0:
                continue
            projectile_id = int(projectile.get('instance_id', 0))
            result[projectile_id] = {
                'danger': danger,
                'time_to_closest': time_to_closest,
                'shooter_slot': shooter_slot,
            }
        return result


def _search_cell(position: Point) -> tuple[int, int]:
    return math.floor(position[0] / SEARCH_CELL_SIZE), math.floor(position[1] / SEARCH_CELL_SIZE)


def _hull_wall_clearance(
    position: Point, direction: Point, hull: Point, walls: tuple[Wall, ...], distance_limit: float,
) -> float:
    direction_x, direction_y = direction
    length, width = hull
    edge_x = position[0] + direction_x * length * 0.5
    edge_y = position[1] + direction_y * length * 0.5
    clearance = distance_limit
    for offset in (-width * 0.5, 0.0, width * 0.5):
        start = (edge_x - direction_y * offset, edge_y + direction_x * offset)
        clearance = min(clearance, wall_distance(start, direction, walls, clearance))
    return clearance


def _damage_attribution(
    previous: dict[str, Any],
    current: dict[str, Any],
    slot: int,
    same_round: bool,
) -> dict[str, float]:
    if not same_round:
        return {'enemy': 0.0, 'ally': 0.0, 'self': 0.0, 'kills': 0.0}
    previous_ids = {_event_id(event) for event in _combat_events(previous)}
    tanks = _tanks(current)
    self_tank = tanks[slot] if 0 <= slot < len(tanks) else {}
    self_alliance = int(self_tank.get('alliance', -1))
    result = {'enemy': 0.0, 'ally': 0.0, 'self': 0.0, 'kills': 0.0}
    for event in _combat_events(current):
        if _event_id(event) in previous_ids:
            continue
        if int(event.get('shooter_slot', -1)) != slot:
            continue
        target_slot = int(event.get('target_slot', -1))
        damage = max(0.0, _number(event.get('damage')))
        target_alliance = int(event.get('target_alliance', -1))
        if target_alliance < 0 and 0 <= target_slot < len(tanks):
            target_alliance = int(tanks[target_slot].get('alliance', -1))
        if target_slot == slot:
            result['self'] += damage
        elif target_alliance == self_alliance:
            result['ally'] += damage
        else:
            result['enemy'] += damage
            if bool(event.get('lethal', False)):
                result['kills'] += 1
    return result


def _visible_enemy_indices(
    state: dict[str, Any], slot: int, *, start: tuple[float, float] | None = None
) -> set[int]:
    tanks = _tanks(state)
    if slot < 0 or slot >= len(tanks):
        return set()
    self_tank = tanks[slot]
    if not _bool(self_tank.get('alive')):
        return set()
    self_alliance = int(self_tank.get('alliance', -1))
    walls = as_walls(_dict(state.get('world')).get('walls'))
    if start is None:
        start = _tank_position(self_tank)
    return {
        enemy_slot
        for enemy_slot, tank in enumerate(tanks)
        if _bool(tank.get('active'))
        and _bool(tank.get('alive'))
        and int(tank.get('alliance', -1)) != self_alliance
        and line_of_sight(start, _tank_position(tank), walls)
    }


def _round_key(state: dict[str, Any], slot: int) -> tuple[Any, ...]:
    match = _match(state)
    return (
        state.get('match_id'),
        int(match.get('round', 0)),
        int(match.get('training_round', 0)),
        slot,
    )


def _map_diagonal(state: dict[str, Any]) -> float:
    world = _dict(state.get('world'))
    return math.hypot(_number(world.get('width'), 1.0), _number(world.get('height'), 1.0))


def _combat_events(state: dict[str, Any]) -> list[dict[str, Any]]:
    value = _match(state).get('combat_events')
    return _list_dicts(value)


def _event_id(event: dict[str, Any]) -> int:
    try:
        return int(event.get('id', -1))
    except (TypeError, ValueError):
        return -1


def _delta(current: dict[str, float], previous: dict[str, float], key: str) -> float:
    return max(0.0, current.get(key, 0.0) - previous.get(key, 0.0))


def _tank_position(tank: dict[str, Any]) -> tuple[float, float]:
    return as_point(tank.get('position'))


def _match(state: dict[str, Any]) -> dict[str, Any]:
    value = state.get('match')
    return value if isinstance(value, dict) else {}


def _dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _tanks(state: dict[str, Any]) -> list[dict[str, Any]]:
    return _list_dicts(state.get('tanks'))


def _list_dicts(value: Any) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        return []
    return [item for item in value if isinstance(item, dict)]


def _stats(state: dict[str, Any], slot: int) -> dict[str, float]:
    for item in _match(state).get('statistics', []):
        if isinstance(item, dict) and int(item.get('slot', -1)) == slot:
            values = item.get('values')
            if isinstance(values, dict):
                return {str(key): _number(value) for key, value in values.items()}
    return {}


def _round_outcome(slot: int, tanks: list[dict[str, Any]], match: dict[str, Any]) -> str:
    if 0 <= slot < len(tanks):
        self_tank = tanks[slot]
        alliance = int(self_tank.get('alliance', -1))
        allies_alive = sum(
            1
            for tank in tanks
            if _bool(tank.get('alive')) and int(tank.get('alliance', -1)) == alliance
        )
        opponents_alive = sum(
            1
            for tank in tanks
            if _bool(tank.get('alive')) and int(tank.get('alliance', -1)) != alliance
        )
        result = str(match.get('round_result', ''))
        if '平局' in result:
            return 'draw'
        if allies_alive > 0 and opponents_alive == 0:
            return 'win'
        if allies_alive == 0:
            return 'loss'
        alliance_name = str(self_tank.get('alliance_name', ''))
        if alliance_name and f'{alliance_name}赢得本局' in result:
            return 'win'
        return 'draw'
    return 'draw'


def _number(value: Any, default: float = 0.0) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError):
        return default
    return result if math.isfinite(result) else default


def _bool(value: Any) -> bool:
    return bool(value)


def _clip(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))
