extends CharacterBody2D

const RADIUS := 3.0
const SPEED := 420.0
const LIFETIME := 3.0
const MAX_BOUNCES := 2
const DAMAGE := 1

var _remaining_life := LIFETIME
var _bounces_left := MAX_BOUNCES
var _shooter: PhysicsBody2D


func launch(shooter: PhysicsBody2D, muzzle_position: Vector2, direction: Vector2) -> void:
	global_position = shooter.global_position
	add_collision_exception_with(shooter)
	_shooter = shooter
	velocity = direction.normalized() * SPEED

	# Sweep from the hull to the muzzle so a barrel touching a wall cannot shoot through it.
	var impact := move_and_collide(muzzle_position - global_position)
	if impact:
		_finish_impact(impact.get_collider())


func _physics_process(delta: float) -> void:
	simulate_tick(delta)


func simulate_tick(delta: float) -> void:
	if is_queued_for_deletion():
		return

	_remaining_life -= delta
	if _remaining_life <= 0.0:
		queue_free()
		return

	var remaining := velocity * delta
	while not remaining.is_zero_approx():
		var impact := move_and_collide(remaining)
		if impact == null:
			return
		var collider := impact.get_collider()
		if not collider is StaticBody2D or _bounces_left == 0:
			_finish_impact(collider)
			return

		_bounces_left -= 1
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
		if int(collider.get("health")) > 0 and is_instance_valid(_shooter) \
				and get_parent().has_method("record_tank_hit"):
			get_parent().record_tank_hit(_shooter, collider, DAMAGE, get_instance_id())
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
		"position": [global_position.x, global_position.y],
		"rotation": global_rotation,
		"velocity": [velocity.x, velocity.y],
		"remaining_life": get_remaining_life(),
		"bounces_left": get_bounces_left(),
		"shooter_instance_id": _shooter.get_instance_id() if is_instance_valid(_shooter) else 0,
		"shooter_collision_exempt": is_instance_valid(_shooter) and _bounces_left == MAX_BOUNCES,
		"radius": RADIUS,
		"damage": DAMAGE,
	}


func _draw() -> void:
	draw_circle(Vector2.ZERO, RADIUS, Color("#292a26"), true, -1.0, true)
