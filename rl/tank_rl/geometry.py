# 奖励函数与观测编码共用的二维几何工具。

from __future__ import annotations

import math
from typing import Any, Iterable

Point = tuple[float, float]
Wall = tuple[float, float, float, float]


def as_point(value: Any) -> Point:
    if isinstance(value, (list, tuple)) and len(value) >= 2:
        return (_number(value[0]), _number(value[1]))
    return (0.0, 0.0)


def as_walls(value: Any) -> tuple[Wall, ...]:
    if not isinstance(value, (list, tuple)):
        return ()
    result: list[Wall] = []
    for wall in value:
        if not isinstance(wall, (list, tuple)) or len(wall) < 4:
            continue
        result.append((_number(wall[0]), _number(wall[1]), _number(wall[2]), _number(wall[3])))
    return tuple(result)


def point_distance(left: Point, right: Point) -> float:
    return math.hypot(left[0] - right[0], left[1] - right[1])


def line_of_sight(start: Point, end: Point, walls: Iterable[Wall]) -> bool:
    # 两点之间没有墙段阻挡时返回 True。
    return not any(segments_intersect(start, end, (wall[0], wall[1]), (wall[2], wall[3])) for wall in walls)


def wall_distance(
    start: Point, unit_direction: Point, walls: tuple[Wall, ...], distance_limit: float,
) -> float:
    hit = _first_wall_hit(start, unit_direction, walls, distance_limit)
    return distance_limit if hit is None else hit[0]


def segments_intersect(a: Point, b: Point, c: Point, d: Point) -> bool:
    # 包含共线重叠情况的标准线段相交检测。
    o1 = _orientation(a, b, c)
    o2 = _orientation(a, b, d)
    o3 = _orientation(c, d, a)
    o4 = _orientation(c, d, b)
    eps = 1e-8
    if o1 * o2 < -eps and o3 * o4 < -eps:
        return True
    if abs(o1) <= eps and _on_segment(a, b, c):
        return True
    if abs(o2) <= eps and _on_segment(a, b, d):
        return True
    if abs(o3) <= eps and _on_segment(c, d, a):
        return True
    if abs(o4) <= eps and _on_segment(c, d, b):
        return True
    return False


def projectile_prediction(
    position: Point,
    velocity: Point,
    remaining_life: float,
    target: Point,
) -> tuple[float, float, bool]:
    # 保留无墙体直线预测接口，供不包含地图信息的调用方使用。
    return projectile_path_prediction(
        position,
        velocity,
        remaining_life,
        target,
        walls=(),
        bounces_left=0,
    )


def projectile_path_prediction(
    position: Point,
    velocity: Point,
    remaining_life: float,
    target: Point,
    walls: Iterable[Wall],
    bounces_left: int = 0,
    *,
    wall_width: float = 6.0,
    projectile_radius: float = 3.0,
) -> tuple[float, float, bool]:
    """预测弹丸在剩余寿命内对目标的最近威胁。

    返回 ``(最近距离, 到达最近点的时间, 是否在某时刻继续接近目标)``。
    按游戏中的矩形墙和圆形弹丸处理剩余反弹。其他坦克的遮挡不在预测中。
    """

    life_left = max(0.0, float(remaining_life))
    speed = math.hypot(velocity[0], velocity[1])
    current_distance = point_distance(position, target)
    if life_left <= 1e-6 or speed <= 1e-6:
        return current_distance, 0.0, False

    wall_list = tuple(walls)
    origin = position
    direction = velocity
    bounces = max(0, int(bounces_left))
    best_distance = current_distance
    best_time = 0.0
    elapsed_time = 0.0
    approaches = False
    eps = 1e-7

    for _ in range(bounces + 1):
        hit = _projectile_wall_hit(
            origin, direction, wall_list, life_left, wall_width, projectile_radius
        )
        hit_time = life_left if hit is None else min(life_left, hit[0])
        end = (
            origin[0] + direction[0] * hit_time,
            origin[1] + direction[1] * hit_time,
        )
        distance, segment_time_to_closest = _segment_closest(origin, end, target, hit_time)
        time_to_closest = elapsed_time + segment_time_to_closest
        if distance < best_distance - eps:
            best_distance = distance
            best_time = time_to_closest
        if time_to_closest > eps and distance < current_distance - eps:
            approaches = True

        if hit is None or hit[0] > life_left + eps or bounces <= 0:
            break

        hit_point = (
            origin[0] + direction[0] * hit[0],
            origin[1] + direction[1] * hit[0],
        )
        normal = hit[1]
        dot = direction[0] * normal[0] + direction[1] * normal[1]
        if dot > 0.0:
            normal = (-normal[0], -normal[1])
            dot = -dot
        reflected = (
            direction[0] - 2.0 * dot * normal[0],
            direction[1] - 2.0 * dot * normal[1],
        )
        origin = (hit_point[0] + normal[0] * 0.05, hit_point[1] + normal[1] * 0.05)
        direction = reflected
        elapsed_time += hit[0]
        life_left = max(0.0, life_left - hit[0])
        bounces -= 1
        if life_left <= eps or math.hypot(direction[0], direction[1]) <= eps:
            break

    return best_distance, best_time, approaches


def _projectile_wall_hit(
    origin: Point, velocity: Point, walls: tuple[Wall, ...], duration: float,
    wall_width: float, radius: float,
) -> tuple[float, Point] | None:
    """求弹心进入扩张矩形的时间，墙角处按圆弧修正接触点和法线。"""
    if wall_width == 0 and radius == 0:
        return _first_wall_hit(origin, velocity, walls, duration)
    x, y = origin
    vx, vy = velocity
    half = wall_width * 0.5
    speed_squared = vx * vx + vy * vy
    best = None
    for x1, y1, x2, y2 in walls:
        # Maze._wall_rect 在墙的两端也各延伸半个墙宽。
        left, right = min(x1, x2) - half, max(x1, x2) + half
        top, bottom = min(y1, y2) - half, max(y1, y2) + half
        face_x = left - radius if vx > 0 else right + radius
        face_y = top - radius if vy > 0 else bottom + radius
        tx = (face_x - x) / vx if vx else -math.inf
        ty = (face_y - y) / vy if vy else -math.inf
        time = max(tx, ty)
        if time > duration:
            continue
        # 起点可能已在外接矩形的圆角区域内。
        px = x + vx * max(time, 0.0)
        py = y + vy * max(time, 0.0)
        if not (left - radius - 1e-7 <= px <= right + radius + 1e-7
                and top - radius - 1e-7 <= py <= bottom + radius + 1e-7):
            continue
        if left <= px <= right or top <= py <= bottom:
            if time < 0.0:
                continue
            normal = (-math.copysign(1.0, vx), 0.0) if tx >= ty else (0.0, -math.copysign(1.0, vy))
        else:
            corner_x = left if px < left else right
            corner_y = top if py < top else bottom
            dx, dy = x - corner_x, y - corner_y
            dot = dx * vx + dy * vy
            discriminant = dot * dot - speed_squared * (dx * dx + dy * dy - radius * radius)
            if discriminant <= 0.0:
                continue
            time = (-dot - math.sqrt(discriminant)) / speed_squared
            if not 0.0 <= time <= duration:
                continue
            normal = ((dx + vx * time) / radius, (dy + vy * time) / radius)
        duration = time
        best = time, normal
    return best


def _first_wall_hit(
    origin: Point,
    direction: Point,
    walls: tuple[Wall, ...],
    life_left: float,
) -> tuple[float, Point] | None:
    best: tuple[float, Point] | None = None
    for wall in walls:
        start = (wall[0], wall[1])
        end = (wall[2], wall[3])
        wall_dx = end[0] - start[0]
        wall_dy = end[1] - start[1]
        denominator = direction[0] * wall_dy - direction[1] * wall_dx
        if abs(denominator) <= 1e-9:
            continue
        offset_x = start[0] - origin[0]
        offset_y = start[1] - origin[1]
        hit_time = (offset_x * wall_dy - offset_y * wall_dx) / denominator
        hit_ratio = (offset_x * direction[1] - offset_y * direction[0]) / denominator
        if hit_time <= 1e-6 or hit_time > life_left + 1e-6:
            continue
        if hit_ratio < -1e-6 or hit_ratio > 1.0 + 1e-6:
            continue
        wall_length = math.hypot(wall_dx, wall_dy)
        if wall_length <= 1e-9:
            continue
        normal = (-wall_dy / wall_length, wall_dx / wall_length)
        if best is None or hit_time < best[0]:
            best = (hit_time, normal)
    return best


def _segment_closest(
    start: Point,
    end: Point,
    target: Point,
    duration: float,
) -> tuple[float, float]:
    dx = end[0] - start[0]
    dy = end[1] - start[1]
    length_sq = dx * dx + dy * dy
    if length_sq <= 1e-12:
        return point_distance(start, target), 0.0
    ratio = ((target[0] - start[0]) * dx + (target[1] - start[1]) * dy) / length_sq
    ratio = max(0.0, min(1.0, ratio))
    closest = (start[0] + dx * ratio, start[1] + dy * ratio)
    return point_distance(closest, target), max(0.0, duration * ratio)


def _orientation(a: Point, b: Point, c: Point) -> float:
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])


def _on_segment(a: Point, b: Point, point: Point) -> bool:
    eps = 1e-8
    return (
        min(a[0], b[0]) - eps <= point[0] <= max(a[0], b[0]) + eps
        and min(a[1], b[1]) - eps <= point[1] <= max(a[1], b[1]) + eps
    )


def _number(value: Any, default: float = 0.0) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError):
        return default
    return result if math.isfinite(result) else default
