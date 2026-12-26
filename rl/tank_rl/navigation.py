"""按实际墙体厚度和真实边长计算奖励距离场。"""

from __future__ import annotations

import heapq
import math
from typing import Any

from .geometry import Point, as_point, as_walls, point_distance, segments_intersect


class NavigationDistance:
    def __init__(self, size: int) -> None:
        self.size = size
        self.key = None
        self.fields: dict[Point, list[float]] = {}

    def prepare(self, world: dict[str, Any]) -> None:
        walls = as_walls(world.get("walls"))
        origin = as_point(world.get("origin"))
        width = max(1.0, float(world.get("width", 1)))
        height = max(1.0, float(world.get("height", 1)))
        margin = max(0.0, float(world.get("wall_width", 0))) / 2
        key = (walls, origin, width, height, margin)
        if key == self.key:
            return
        self.key = key
        self.walls = walls
        self.margin = margin
        self.origin = origin
        self.cell = (width / self.size, height / self.size)
        self.points = [
            (origin[0] + (x + .5) * self.cell[0], origin[1] + (y + .5) * self.cell[1])
            for y in range(self.size) for x in range(self.size)
        ]
        self.edges: list[list[tuple[int, float]]] = [[] for _ in self.points]
        free = [self._clear(point, point) for point in self.points]
        for index, point in enumerate(self.points):
            if not free[index]:
                continue
            x, y = index % self.size, index // self.size
            for dx, dy in ((1, 0), (0, 1), (1, 1), (-1, 1)):
                nx, ny = x + dx, y + dy
                if not (0 <= nx < self.size and ny < self.size):
                    continue
                other = ny * self.size + nx
                if free[other] and self._clear(point, self.points[other]):
                    distance = point_distance(point, self.points[other])
                    self.edges[index].append((other, distance))
                    self.edges[other].append((index, distance))
        self.free = free
        self.fields.clear()

    def distance(self, start: Point, goal: Point) -> float:
        if self._clear(start, goal):
            return point_distance(start, goal)
        if goal not in self.fields:
            distances = [math.inf] * len(self.points)
            queue = []
            for index, distance in self._connections(goal):
                distances[index] = distance
                heapq.heappush(queue, (distance, index))
            while queue:
                distance, index = heapq.heappop(queue)
                if distance != distances[index]:
                    continue
                for other, cost in self.edges[index]:
                    candidate = distance + cost
                    if candidate < distances[other]:
                        distances[other] = candidate
                        heapq.heappush(queue, (candidate, other))
            # 只保留近期目标，避免随敌人移动无限积累。
            if len(self.fields) >= 16:
                self.fields.pop(next(iter(self.fields)))
            self.fields[goal] = distances
        field = self.fields[goal]
        return min((cost + field[index] for index, cost in self._connections(start)), default=math.inf)

    def _connections(self, point: Point) -> list[tuple[int, float]]:
        gx = math.floor((point[0] - self.origin[0]) / self.cell[0])
        gy = math.floor((point[1] - self.origin[1]) / self.cell[1])
        connections = []
        for y in range(max(0, gy - 2), min(self.size, gy + 3)):
            for x in range(max(0, gx - 2), min(self.size, gx + 3)):
                index = y * self.size + x
                if self.free[index] and self._clear(point, self.points[index]):
                    connections.append((index, point_distance(point, self.points[index])))
        return connections

    def _clear(self, start: Point, end: Point) -> bool:
        for x1, y1, x2, y2 in self.walls:
            if (
                max(start[0], end[0]) + self.margin < min(x1, x2)
                or min(start[0], end[0]) - self.margin > max(x1, x2)
                or max(start[1], end[1]) + self.margin < min(y1, y2)
                or min(start[1], end[1]) - self.margin > max(y1, y2)
            ):
                continue
            a, b = (x1, y1), (x2, y2)
            if segments_intersect(start, end, a, b):
                return False
            if min(_point_segment(start, a, b), _point_segment(end, a, b),
                   _point_segment(a, start, end), _point_segment(b, start, end)) < self.margin:
                return False
        return True


def _point_segment(point: Point, start: Point, end: Point) -> float:
    dx, dy = end[0] - start[0], end[1] - start[1]
    length_sq = dx * dx + dy * dy
    if length_sq == 0:
        return point_distance(point, start)
    ratio = max(0.0, min(1.0, ((point[0] - start[0]) * dx + (point[1] - start[1]) * dy) / length_sq))
    return point_distance(point, (start[0] + ratio * dx, start[1] + ratio * dy))
