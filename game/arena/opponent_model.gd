extends RefCounted

const Tank := preload("res://tank/tank.gd")
const Bullet := preload("res://projectile/bullet.gd")
const SAMPLE := 0.1
const HISTORY := 40

# 前进、停车、倒退、左转、右转。只从已经发生的运动更新频率。
var _history: Array[int] = []
var _rotation: float
var _enemy: Tank
var _elapsed := 0.0
var points := PackedVector2Array()
var weights := PackedFloat32Array()
var aim := Vector2.ZERO


func _init(enemy: Tank) -> void:
	_enemy = enemy
	_rotation = enemy.global_rotation


func observe(delta: float) -> void:
	_elapsed += delta
	if _elapsed < SAMPLE:
		return
	_elapsed -= SAMPLE
	var turn := angle_difference(_rotation, _enemy.global_rotation)
	_rotation = _enemy.global_rotation
	var speed := _enemy.get_actual_velocity().dot(_enemy.global_transform.x)
	var action := 1
	if absf(speed) > 12.0:
		action = 0 if speed > 0 else 2
		if absf(turn) > 0.08:
			action = 3 if turn < 0 else 4
	_history.append(action)
	if _history.size() > HISTORY:
		_history.pop_front()


func predict(origin: Vector2, muzzle: float) -> void:
	var position := _enemy.global_position
	var velocity := _enemy.get_actual_velocity()
	var flight := clampf((origin.distance_to(position) - muzzle) / Bullet.SPEED, 0.0, 0.85)
	flight = clampf((origin.distance_to(position + velocity * flight) - muzzle) / Bullet.SPEED, 0.0, 0.85)
	var forward := _enemy.global_transform.x * _enemy.max_speed
	var moving := velocity if velocity.length() > 12.0 else forward
	var angle := flight * _enemy.max_turn_speed * 0.5
	var branches := [forward, Vector2.ZERO, -forward, moving.rotated(-angle), moving.rotated(angle)]
	points.clear()
	weights.clear()
	var hit := KinematicCollision2D.new()
	for index in range(branches.size() + 1):
		var motion: Vector2 = velocity if index == 0 else branches[index - 1]
		motion *= flight
		if not motion.is_zero_approx() and _enemy.test_move(_enemy.global_transform, motion, hit):
			motion = hit.get_travel()
		points.append(position + motion)
		var weight := 0.56 if index == 0 else 0.44 * (1 + _history.count(index - 1)) / (5 + _history.size())
		weights.append(weight)
	aim = points[0]
	var best := -INF
	for point in points:
		var score := chance(origin, origin.direction_to(point))
		if score > best:
			best = score
			aim = point


func chance(origin: Vector2, heading: Vector2) -> float:
	var probability := 0.0
	for index in range(points.size()):
		var offset := points[index] - origin
		if offset.dot(heading) > 0.0 and absf(offset.cross(heading)) < 13.0:
			probability += weights[index]
	return probability


# 除了命中率，比较新弹道能额外封住多少可达出口，重叠火力只计一次。
func denial(origin: Vector2, heading: Vector2, existing: Array) -> float:
	var covered := 0
	var reachable := 0
	for point in points:
		if point.distance_to(_enemy.global_position) < 18.0:
			continue
		reachable += 1
		var offset := point - origin
		if offset.dot(heading) <= 0.0 or absf(offset.cross(heading)) > 23.0:
			continue
		var blocked := false
		for shot in existing:
			var travel: Vector2 = point - shot.global_position
			var direction: Vector2 = shot.velocity.normalized()
			if direction.dot(travel) > 0.0 and absf(direction.cross(travel)) < 20.0:
				blocked = true
				break
		if not blocked:
			covered += 1
	return float(covered) / maxi(1, reachable)
