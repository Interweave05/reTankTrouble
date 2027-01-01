@tool
extends CharacterBody2D

signal health_changed(remaining: int)
signal destroyed

const BULLET_SCENE := preload("res://projectile/bullet.tscn")
const MatchSettings := preload("res://arena/match_settings.gd")
const HIT_DURATION := 0.18
const DESTRUCTION_DURATION := 0.4
const DESTRUCTION_SCALE := 1.18
const BURST_OFFSETS := [
	Vector2(-24, -12), Vector2(-10, 22), Vector2(13, -23),
	Vector2(26, 6), Vector2(11, 18),
]

@export var hull_color := Color("#438348"):
	set(value):
		hull_color = value
		queue_redraw()
@export var max_speed := 155.0
@export var max_turn_speed := 3.0
@export_range(1, 99) var max_health := 3

var alliance := 0
var fire_interval: float = MatchSettings.DEFAULTS.cooldown
var _throttle := 0.0
var _steering := 0.0
var _fire_cooldown := 0.0
var _actual_velocity := Vector2.ZERO
var _wall_blocked_distance := 0.0
var _wall_blocked_seconds := 0.0
var _wall_contacts := 0
var _touching_wall := false
var _hit_progress := 1.0
var _hit_tween: Tween
var _destruction_progress := 0.0
var _turn_query := PhysicsShapeQueryParameters2D.new()

@onready var _muzzle: Marker2D = $Muzzle
@onready var _hull_collider: CollisionShape2D = $CollisionShape2D
@onready var health := max_health


func _ready() -> void:
	_turn_query.shape = _hull_collider.shape
	_turn_query.exclude = [get_rid()]


func get_turn_clearance() -> float:
	var hull_shape := _hull_collider.shape as RectangleShape2D
	return hull_shape.size.length() * 0.5


func disable_collision() -> void:
	collision_layer = 0
	collision_mask = 0
	_hull_collider.set_deferred("disabled", true)


func take_damage(amount: int) -> void:
	if health == 0 or amount <= 0:
		return
	health = maxi(0, health - amount)
	if _hit_tween:
		_hit_tween.kill()
	if health == 0:
		_throttle = 0.0
		_steering = 0.0
		_actual_velocity = Vector2.ZERO
		disable_collision()
		queue_redraw()
		destroyed.emit()
		create_tween().tween_method(_update_destruction, 0.0, 1.0, DESTRUCTION_DURATION)
	else:
		_update_hit(0.0)
		_hit_tween = create_tween()
		_hit_tween.tween_method(_update_hit, 0.0, 1.0, HIT_DURATION)
	health_changed.emit(health)


func set_drive(throttle: float, steering: float) -> void:
	_throttle = clampf(throttle, -1.0, 1.0)
	_steering = clampf(steering, -1.0, 1.0)


func get_drive_command() -> Vector2:
	return Vector2(_throttle, _steering)


func get_actual_velocity() -> Vector2:
	return _actual_velocity


func get_wall_blocked_distance() -> float:
	return _wall_blocked_distance


func get_wall_contacts() -> int:
	return _wall_contacts


func get_wall_blocked_seconds() -> float:
	return _wall_blocked_seconds


func get_fire_cooldown() -> float:
	return _fire_cooldown


func get_agent_motion_profile() -> Dictionary:
	var collision_size := Vector2.ZERO
	if _hull_collider.shape is RectangleShape2D:
		collision_size = (_hull_collider.shape as RectangleShape2D).size
	return {
		"collision_shape": "rectangle",
		"collision_size": [collision_size.x, collision_size.y],
		"max_speed": max_speed,
		"max_turn_speed": max_turn_speed,
		"fire_cooldown": fire_interval,
		"muzzle_offset": [_muzzle.position.x, _muzzle.position.y],
	}


func try_fire(simulate_manually := false, angle := INF) -> bool:
	if health == 0 or _fire_cooldown > 0.0:
		return false

	_fire_cooldown = fire_interval
	var bullet := BULLET_SCENE.instantiate()
	get_parent().add_child(bullet)
	if simulate_manually:
		bullet.set_physics_process(false)
	if get_parent().has_method("record_tank_shot"):
		get_parent().record_tank_shot(self, bullet)
	var direction := global_transform.x
	var muzzle := _muzzle.global_position
	if is_finite(angle):
		direction = Vector2.from_angle(angle)
		muzzle = global_position + (muzzle - global_position).rotated(angle - global_rotation)
	bullet.launch(self, muzzle, direction)
	return true


func _physics_process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	simulate_tick(delta)


func simulate_tick(delta: float, measure_wall_contact := false) -> void:
	if health == 0:
		return
	_fire_cooldown = MatchSettings.tick_timer(_fire_cooldown, delta)
	var before := position
	move_drive(delta, measure_wall_contact)
	var distance := position.distance_to(before)
	if distance > 0.0 and get_parent().has_method("record_tank_distance"):
		get_parent().record_tank_distance(self, distance)


# 客户端回放未确认输入时只计算运动，不重复结算里程或冷却。
func move_drive(delta: float, measure_wall_contact := false) -> void:
	var turn := _steering * max_turn_speed * delta
	if not is_zero_approx(turn):
		_turn_query.transform = global_transform.rotated_local(turn) * _hull_collider.transform
		_turn_query.collision_mask = collision_mask
		if get_world_2d().direct_space_state.intersect_shape(_turn_query, 1).is_empty():
			rotation = wrapf(rotation + turn, -PI, PI)
	var position_before_move := position
	var motion := transform.x * _throttle * max_speed * delta
	var collision := move_and_collide(motion)
	if measure_wall_contact:
		var blocked := 0.0
		if collision != null and collision.get_collider() is StaticBody2D:
			blocked = clampf(collision.get_remainder().dot(motion.normalized()), 0.0, motion.length())
		_wall_blocked_distance += blocked
		if blocked > 0.0:
			_wall_blocked_seconds += delta
		if blocked > 0.0 and not _touching_wall:
			_wall_contacts += 1
		_touching_wall = blocked > 0.0
	var displacement := position - position_before_move
	_actual_velocity = displacement / delta


func _draw() -> void:
	if not Engine.is_editor_hint() and health == 0:
		_draw_destruction()
		return

	var tracks := Color("#313530")
	var flash := (1.0 - _hit_progress) ** 2
	var body_color := hull_color.lerp(Color("#fff3c8"), 0.82 * flash)
	draw_rect(Rect2(-15, -12, 30, 5), tracks)
	draw_rect(Rect2(-15, 7, 30, 5), tracks)
	draw_rect(Rect2(-13, -9, 26, 18), body_color)
	draw_rect(Rect2(-9, -6, 6, 12), body_color.lightened(0.22))
	draw_rect(Rect2(1, -2, 19, 4), body_color.darkened(0.24))
	draw_circle(Vector2.ZERO, 6.0, body_color.darkened(0.12))

	if _hit_progress < 1.0:
		var spark_color := Color(0.87, 0.47, 0.10, 1.0 - _hit_progress)
		var spread := lerpf(0.65, 1.15, _hit_progress)
		for offset: Vector2 in BURST_OFFSETS:
			var start := offset * spread
			draw_line(start, start + offset.normalized() * 5.0, spark_color, 2.0, true)


func _update_hit(progress: float) -> void:
	_hit_progress = progress
	queue_redraw()


func _update_destruction(progress: float) -> void:
	_destruction_progress = progress
	queue_redraw()


func _draw_destruction() -> void:
	var progress := _destruction_progress
	if progress >= 1.0:
		return

	draw_set_transform(Vector2.ZERO, 0.0, Vector2.ONE * DESTRUCTION_SCALE)
	var flash := maxf(0.0, 1.0 - progress * 4.0)
	if flash > 0.0:
		draw_circle(Vector2.ZERO, lerpf(10.0, 15.0, 1.0 - flash),
			Color(0.88, 0.53, 0.17, 0.72 * flash), true, -1.0, true)
		draw_circle(Vector2.ZERO, 6.0, Color(1.0, 0.85, 0.54, flash), true, -1.0, true)

	var fragment_color := hull_color.darkened(0.45)
	fragment_color.a = 1.0 - progress
	var spread := lerpf(0.35, 1.0, 1.0 - (1.0 - progress) ** 2)
	for offset: Vector2 in BURST_OFFSETS:
		var center := offset * spread
		draw_rect(Rect2(center - Vector2(2, 1.5), Vector2(4, 3)), fragment_color)
