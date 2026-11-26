@tool
extends CharacterBody2D

@export var hull_color := Color("#438348"):
	set(value):
		hull_color = value
		queue_redraw()
@export var max_speed := 155.0
@export var max_turn_speed := 3.0

var _throttle := 0.0
var _steering := 0.0


func set_drive(throttle: float, steering: float) -> void:
	_throttle = clampf(throttle, -1.0, 1.0)
	_steering = clampf(steering, -1.0, 1.0)


func _physics_process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	rotation = wrapf(rotation + _steering * max_turn_speed * delta, -PI, PI)
	move_and_collide(transform.x * _throttle * max_speed * delta)


func _draw() -> void:
	var tracks := Color("#313530")
	draw_rect(Rect2(-15, -12, 30, 5), tracks)
	draw_rect(Rect2(-15, 7, 30, 5), tracks)
	draw_rect(Rect2(-13, -9, 26, 18), hull_color)
	draw_rect(Rect2(-9, -6, 6, 12), hull_color.lightened(0.22))
	draw_rect(Rect2(1, -2, 19, 4), hull_color.darkened(0.24))
	draw_circle(Vector2.ZERO, 6.0, hull_color.darkened(0.12))
