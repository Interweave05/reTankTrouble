@tool
extends Node2D

const FLOOR_COLOR := Color("#e7e7e2")
const WALL_COLOR := Color("#393a36")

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
