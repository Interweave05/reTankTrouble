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
@export var wall_points := PackedVector2Array():
	set(value):
		wall_points = value
		queue_redraw()


func randomize_layout(
	green_spawn: Vector2, red_spawn: Vector2, layout_seed: int, density: int = 1,
) -> void:
	# Grid cells are the clear spaces. Wall keys occupy the edges between them.
	var cell_size := size / Vector2(GRID_SIZE)
	var green_exit := Vector2i(green_spawn / cell_size) * 2 + Vector2i.ONE + Vector2i.RIGHT
	var red_exit := Vector2i(red_spawn / cell_size) * 2 + Vector2i.ONE + Vector2i.LEFT
	var candidates: Array[Vector2i] = []
	for y in range(GRID_SIZE.y):
		for x in range(GRID_SIZE.x):
			var center := Vector2i(x, y) * 2 + Vector2i.ONE
			if x + 1 < GRID_SIZE.x:
				candidates.append(center + Vector2i.RIGHT)
			if y + 1 < GRID_SIZE.y:
				candidates.append(center + Vector2i.DOWN)
	candidates.erase(green_exit)
	candidates.erase(red_exit)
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
	for edge in candidates:
		edges[edge] = true
		if not _grid_is_connected(edges):
			edges.erase(edge)
			continue

		var half_wall := Vector2.DOWN if edge.x % 2 == 0 else Vector2.RIGHT
		points.append((Vector2(edge) - half_wall) * cell_size * 0.5)
		points.append((Vector2(edge) + half_wall) * cell_size * 0.5)
		if edges.size() == target:
			break
	wall_points = points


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
	var points := _all_wall_points()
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
	var points := _all_wall_points()
	for index in range(0, points.size() - 1, 2):
		draw_rect(_wall_rect(points[index], points[index + 1]), WALL_COLOR)


func _all_wall_points() -> PackedVector2Array:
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
