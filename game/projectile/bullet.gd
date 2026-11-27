extends CharacterBody2D

const RADIUS := 3.0
const SPEED := 420.0
const LIFETIME := 3.0
const MAX_BOUNCES := 2
const DAMAGE := 1

var _remaining_life := LIFETIME
var _bounces_left := MAX_BOUNCES
var _shooter: PhysicsBody2D
var _self_damage_after_bounce := false


func launch(
	shooter: PhysicsBody2D, muzzle_position: Vector2, direction: Vector2,
	self_damage: bool = false,
) -> void:
	global_position = shooter.global_position
	add_collision_exception_with(shooter)
	_shooter = shooter
	if self_damage:
		_self_damage_after_bounce = true
	velocity = direction.normalized() * SPEED

	# Sweep from the hull to the muzzle so a barrel touching a wall cannot shoot through it.
	var impact := move_and_collide(muzzle_position - global_position)
	if impact:
		_finish_impact(impact.get_collider())


func _physics_process(delta: float) -> void:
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
		if _self_damage_after_bounce and is_instance_valid(_shooter):
			remove_collision_exception_with(_shooter)
			_self_damage_after_bounce = false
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
			get_parent().record_tank_hit(_shooter, DAMAGE)
		collider.take_damage(DAMAGE)


func _draw() -> void:
	draw_circle(Vector2.ZERO, RADIUS, Color("#292a26"), true, -1.0, true)
