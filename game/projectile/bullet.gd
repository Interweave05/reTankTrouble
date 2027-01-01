extends CharacterBody2D

const RADIUS := 3.0
const SPEED := 420.0
const MatchSettings := preload("res://arena/match_settings.gd")
const DAMAGE := 1

var _remaining_life: float = MatchSettings.DEFAULTS.lifetime
var _bounces_left: int = MatchSettings.DEFAULTS.bounces
var _has_bounced := false
var _shooter: PhysicsBody2D
var bounce_points := PackedVector2Array()
var network_id := 0
var shooter_slot := -1


func launch(shooter: PhysicsBody2D, muzzle_position: Vector2, direction: Vector2) -> void:
	_remaining_life = GameSession.match_rules.lifetime
	_bounces_left = GameSession.match_rules.bounces
	global_position = shooter.global_position
	add_collision_exception_with(shooter)
	_shooter = shooter
	velocity = direction.normalized() * SPEED

	_travel(muzzle_position - global_position)


func _physics_process(delta: float) -> void:
	simulate_tick(delta)


func simulate_tick(delta: float) -> void:
	if is_queued_for_deletion():
		return

	var travel_time := minf(delta, _remaining_life)
	_remaining_life = MatchSettings.tick_timer(_remaining_life, delta)
	_travel(velocity * travel_time)
	if _remaining_life <= 0.0:
		queue_free()


func _travel(remaining: Vector2) -> void:
	while not remaining.is_zero_approx():
		var impact := move_and_collide(remaining)
		if impact == null:
			return
		var collider := impact.get_collider()
		if not collider is StaticBody2D or _bounces_left == 0:
			_finish_impact(collider)
			return

		_bounces_left -= 1
		_has_bounced = true
		if shooter_slot >= 0:
			bounce_points.append(position)
		if is_instance_valid(_shooter):
			remove_collision_exception_with(_shooter)
		if is_instance_valid(_shooter) and get_parent().has_method("record_wall_bounce"):
			get_parent().record_wall_bounce(_shooter)
		var normal := impact.get_normal()
		velocity = velocity.bounce(normal)
		remaining = impact.get_remainder().bounce(normal)


func _finish_impact(collider: Object) -> void:
	queue_free()
	if is_instance_valid(collider) and collider.has_method("take_damage"):
		if is_instance_valid(_shooter) and get_parent().has_method("can_damage") \
				and not get_parent().can_damage(_shooter, collider):
			return
		if is_instance_valid(_shooter) and get_parent().has_method("apply_tank_hit"):
			get_parent().apply_tank_hit(_shooter, collider, DAMAGE, get_instance_id())
		else:
			collider.take_damage(DAMAGE)


func get_remaining_life() -> float:
	return maxf(0.0, _remaining_life)


func get_bounces_left() -> int:
	return maxi(0, _bounces_left)


func get_shooter() -> PhysicsBody2D:
	return _shooter if is_instance_valid(_shooter) else null


func get_state() -> Dictionary:
	return {
		"instance_id": get_instance_id(),
		"position": [position.x, position.y],
		"rotation": rotation,
		"velocity": [velocity.x, velocity.y],
		"remaining_life": get_remaining_life(),
		"bounces_left": get_bounces_left(),
		"shooter_instance_id": _shooter.get_instance_id() if is_instance_valid(_shooter) else 0,
		"shooter_collision_exempt": is_instance_valid(_shooter) and not _has_bounced,
		"radius": RADIUS,
		"damage": DAMAGE,
	}


func _draw() -> void:
	draw_circle(Vector2.ZERO, RADIUS, Color("#292a26"), true, -1.0, true)
