@tool
extends Node2D

const FLOOR_COLOR := Color("#e7e7e2")
const WALL_COLOR := Color("#393a36")
const GRID_SIZE := Vector2i(9, 6)
const DIRECTIONS := [Vector2i.RIGHT, Vector2i.DOWN, Vector2i.LEFT, Vector2i.UP]
const WALL_COUNT_RANGES := [Vector2i(10, 16), Vector2i(20, 26), Vector2i(32, 38)]

@export var size := Vector2(900, 600):
	set(value):
		size = value
		queue_redraw()
@export var wall_width := 6.0:
	set(value):
		wall_width = value
		queue_redraw()
# Every consecutive pair describes one straight wall.
@export var wall_points := PackedVector2Array([
	Vector2(200, 0), Vector2(200, 100), Vector2(700, 0), Vector2(700, 100),
	Vector2(400, 100), Vector2(500, 100), Vector2(300, 100), Vector2(300, 200),
	Vector2(600, 100), Vector2(600, 200), Vector2(200, 200), Vector2(300, 200),
	Vector2(600, 200), Vector2(700, 200), Vector2(0, 300), Vector2(200, 300),
	Vector2(400, 300), Vector2(500, 300), Vector2(700, 300), Vector2(900, 300),
	Vector2(200, 500), Vector2(200, 600), Vector2(700, 500), Vector2(700, 600),
	Vector2(400, 500), Vector2(500, 500), Vector2(300, 400), Vector2(300, 500),
	Vector2(600, 400), Vector2(600, 500), Vector2(200, 400), Vector2(300, 400),
	Vector2(600, 400), Vector2(700, 400),
]):
	set(value):
		wall_points = value
		queue_redraw()

var _drive_clearance: Array[Rect2] = []


var safe_starts: Array[int] = []


func randomize_layout(layout_seed: int, density: int = 1, prefer_loops := true, symmetric := false) -> void:
	safe_starts.clear()
	for attempt in range(8 if prefer_loops else 1):
		_generate(layout_seed + attempt * 104729, density, prefer_loops, symmetric)
		if not prefer_loops or _find_safe_starts(symmetric):
			return
	# 重试耗尽时使用各密度均有安全出生组合的固定种子。
	_generate(789, density, true, symmetric)
	_find_safe_starts(symmetric)


func _cell_center(id: int) -> Vector2:
	return (Vector2(id % GRID_SIZE.x, id / GRID_SIZE.x) + Vector2.ONE * 0.5) * size / Vector2(GRID_SIZE)


func separated(a: Vector2, b: Vector2) -> bool:
	for i in range(0, wall_points.size(), 2):
		if Geometry2D.segment_intersects_segment(a, b, wall_points[i], wall_points[i + 1]) != null:
			return true
	return false


# 预先寻找四个互相隔墙、各有至少两个出口的格子，保证预览与人数无关。
func _find_safe_starts(symmetric: bool) -> bool:
	var cells: Array[int] = []
	var bounds := Rect2i(Vector2i.ZERO, GRID_SIZE)
	for id in range(GRID_SIZE.x * GRID_SIZE.y):
		var cell := Vector2i(id % GRID_SIZE.x, id / GRID_SIZE.x)
		if symmetric and cell.x >= (GRID_SIZE.x >> 1):
			continue
		var exits := 0
		for direction: Vector2i in DIRECTIONS:
			var neighbor := cell + direction
			if bounds.has_point(neighbor) and not separated(_cell_center(id), _cell_center(neighbor.y * GRID_SIZE.x + neighbor.x)):
				exits += 1
		if exits >= 2:
			cells.append(id)
	for first in range(cells.size()):
		var chosen: Array[int] = []
		for j in range(cells.size()):
			var id := cells[(first + j) % cells.size()]
			var group: Array[int] = [id]
			if symmetric:
				group.append(id + GRID_SIZE.x - 1 - 2 * (id % GRID_SIZE.x))
			var candidate := chosen.duplicate()
			for next in group:
				var valid := true
				for previous in candidate:
					var a := _cell_center(previous)
					var b := _cell_center(next)
					if a.distance_to(b) < 180.0 or not separated(a, b):
						valid = false
						break
				if not valid:
					break
				candidate.append(next)
			if candidate.size() == chosen.size() + group.size():
				chosen = candidate
			if chosen.size() == 4:
				safe_starts = chosen
				return true
	return false


func _generate(layout_seed: int, density: int, prefer_loops: bool, symmetric: bool) -> void:
	# Grid cells are the clear spaces. Wall keys occupy the edges between them.
	var cell_size := size / Vector2(GRID_SIZE)
	var candidates: Array[Vector2i] = []
	for y in range(GRID_SIZE.y):
		for x in range(GRID_SIZE.x):
			var center := Vector2i(x, y) * 2 + Vector2i.ONE
			if x + 1 < GRID_SIZE.x:
				candidates.append(center + Vector2i.RIGHT)
			if y + 1 < GRID_SIZE.y:
				candidates.append(center + Vector2i.DOWN)
	if symmetric:
		candidates = candidates.filter(func(edge: Vector2i) -> bool: return edge.x <= GRID_SIZE.x)
	var rng := RandomNumberGenerator.new()
	rng.seed = layout_seed
	for index in range(candidates.size() - 1, 0, -1):
		var other := rng.randi_range(0, index)
		var edge := candidates[index]
		candidates[index] = candidates[other]
		candidates[other] = edge

	var edges := {}
	var wall_count: Vector2i = WALL_COUNT_RANGES[clampi(density, 0, WALL_COUNT_RANGES.size() - 1)]
	var target := rng.randi_range(wall_count.x, wall_count.y)
	var points := PackedVector2Array()
	# 优先保留环路。高密度下仅在无法凑足墙数时才允许形成死胡同。
	var first_pass := candidates.size()
	var index := 0
	while index < candidates.size():
		var edge := candidates[index]
		index += 1
		var group: Array[Vector2i] = [edge]
		if symmetric and edge.x < GRID_SIZE.x:
			group.append(Vector2i(2 * GRID_SIZE.x - edge.x, edge.y))
		if edges.size() + group.size() > target:
			continue
		var retry := false
		for side in group:
			if prefer_loops and index <= first_pass and _creates_dead_end(side, edges):
				retry = true
				break
			edges[side] = true
		if retry or not _grid_is_connected(edges):
			for side in group:
				edges.erase(side)
			if retry:
				candidates.append(edge)
			continue
		for side in group:
			var half_wall := Vector2.DOWN if side.x % 2 == 0 else Vector2.RIGHT
			points.append((Vector2(side) - half_wall) * cell_size * 0.5)
			points.append((Vector2(side) + half_wall) * cell_size * 0.5)
		if edges.size() == target:
			break
	wall_points = points


func _creates_dead_end(edge: Vector2i, edges: Dictionary) -> bool:
	var axis := Vector2i.RIGHT if edge.x % 2 == 0 else Vector2i.DOWN
	for center: Vector2i in [edge - axis, edge + axis]:
		var exits := 0
		for direction: Vector2i in DIRECTIONS:
			var side := center + direction
			if side.x <= 0 or side.y <= 0 or side.x >= 2 * GRID_SIZE.x or side.y >= 2 * GRID_SIZE.y:
				continue
			if side != edge and not edges.has(side):
				exits += 1
		if exits < 2:
			return true
	return false


func build_routes(tank_radius: float) -> AStar2D:
	_drive_clearance.clear()
	var points := all_wall_points()
	for index in range(0, points.size() - 1, 2):
		_drive_clearance.append(_wall_rect(points[index], points[index + 1]).grow(tank_radius + 2.0))

	var routes := AStar2D.new()
	var cell_size := size / Vector2(GRID_SIZE)
	for y in range(GRID_SIZE.y):
		for x in range(GRID_SIZE.x):
			var id := y * GRID_SIZE.x + x
			var center := to_global((Vector2(x, y) + Vector2(0.5, 0.5)) * cell_size)
			routes.add_point(id, center)
			if x > 0 and can_drive_between(center, routes.get_point_position(id - 1)):
				routes.connect_points(id, id - 1)
			var above := id - GRID_SIZE.x
			if y > 0 and can_drive_between(center, routes.get_point_position(above)):
				routes.connect_points(id, above)
	return routes


func can_drive_between(start: Vector2, end: Vector2) -> bool:
	var from := to_local(start)
	var to := to_local(end)
	var bounds := Rect2(from, to - from).abs().grow(0.1)
	for wall in _drive_clearance:
		if not bounds.intersects(wall):
			continue
		if wall.has_point(from) or wall.has_point(to):
			return false
		var corners := [wall.position, Vector2(wall.end.x, wall.position.y),
			wall.end, Vector2(wall.position.x, wall.end.y)]
		for index in range(corners.size()):
			if Geometry2D.segment_intersects_segment(from, to, corners[index], corners[(index + 1) % 4]) != null:
				return false
	return true


func _grid_is_connected(edges: Dictionary) -> bool:
	var bounds := Rect2i(Vector2i.ZERO, GRID_SIZE)
	var visited := {Vector2i.ZERO: true}
	var pending: Array[Vector2i] = [Vector2i.ZERO]
	while not pending.is_empty():
		var cell: Vector2i = pending.pop_back()
		for direction: Vector2i in DIRECTIONS:
			var neighbor := cell + direction
			var edge := cell * 2 + Vector2i.ONE + direction
			if bounds.has_point(neighbor) and not edges.has(edge) and not visited.has(neighbor):
				visited[neighbor] = true
				pending.append(neighbor)
	return visited.size() == GRID_SIZE.x * GRID_SIZE.y


func _ready() -> void:
	if Engine.is_editor_hint():
		return

	var walls := StaticBody2D.new()
	walls.name = "Walls"
	add_child(walls)
	var points := all_wall_points()
	for index in range(0, points.size() - 1, 2):
		var wall := _wall_rect(points[index], points[index + 1])
		var shape := RectangleShape2D.new()
		shape.size = wall.size
		var collider := CollisionShape2D.new()
		collider.shape = shape
		collider.position = wall.get_center()
		walls.add_child(collider)


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), FLOOR_COLOR)
	var points := all_wall_points()
	for index in range(0, points.size() - 1, 2):
		draw_rect(_wall_rect(points[index], points[index + 1]), WALL_COLOR)


func all_wall_points() -> PackedVector2Array:
	var points := PackedVector2Array([
		Vector2.ZERO, Vector2(size.x, 0),
		Vector2(size.x, 0), size,
		size, Vector2(0, size.y),
		Vector2(0, size.y), Vector2.ZERO,
	])
	points.append_array(wall_points)
	return points


func _wall_rect(start: Vector2, end: Vector2) -> Rect2:
	return Rect2(start, end - start).abs().grow(wall_width * 0.5)
