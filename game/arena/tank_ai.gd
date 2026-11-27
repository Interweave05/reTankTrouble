extends RefCounted

const AIM_TOLERANCE := 0.12
const TARGET_REFRESH := 0.35
const SHOT_INTERVAL := 0.62
const SHOT_RANGE := 550.0
const PROGRESS_DISTANCE := 24.0
const REPOSITION_REACHED := 10.0
const Bullet := preload("res://projectile/bullet.gd")
const Maze := preload("res://arena/maze.gd")

var _tank: CharacterBody2D
var _maze: Maze
var _routes: AStar2D
var _target: CharacterBody2D
var _path := PackedVector2Array()
var _waypoint := 0
var _refresh_left := 0.0
var _shot_wait := SHOT_INTERVAL
var _shot_shape := CircleShape2D.new()
var _progress_origin := Vector2.ZERO
var _progress_target: CharacterBody2D
var _progress_target_health := 0
var _progress_left := 0.0
var _reposition := Vector2.INF


func _init(tank: CharacterBody2D, maze: Maze, routes: AStar2D) -> void:
	_tank = tank
	_maze = maze
	_routes = routes
	_shot_shape.radius = Bullet.RADIUS
	_reset_progress()


func step(delta: float, opponents: Array) -> void:
	_refresh_left -= delta
	_shot_wait = maxf(0.0, _shot_wait - delta)
	if _target == null or _target.get("health") == 0 or _refresh_left <= 0.0:
		_plan_route(opponents)
	if _target == null:
		_tank.set_drive(0, 0)
		return

	var origin := _tank.global_position
	_watch_progress(delta)
	if _reposition != Vector2.INF:
		if origin.distance_to(_reposition) >= REPOSITION_REACHED:
			_drive_toward(_reposition, 0.85)
			return
		_reposition = Vector2.INF
		_plan_route(opponents)
		_reset_progress()
		if _target == null:
			_tank.set_drive(0, 0)
			return

	var offset := _target.global_position - origin
	var aim_error := wrapf(offset.angle() - _tank.global_rotation, -PI, PI)
	if _has_clear_shot(_target.global_position):
		var throttle := 0.0
		if absf(aim_error) < 0.35 and offset.length() > 130.0 and _maze.can_drive_between(origin, _target.global_position):
			throttle = 0.72
		_tank.set_drive(throttle, aim_error * 3.0)
		if absf(aim_error) <= AIM_TOLERANCE and _shot_wait == 0.0:
			var heading := _tank.global_transform.x.normalized()
			if _has_clear_shot(origin + heading * offset.length()):
				_tank.try_fire()
				_shot_wait = SHOT_INTERVAL
		return

	while _waypoint < _path.size() and origin.distance_to(_path[_waypoint]) < 10.0:
		_waypoint += 1
	if _waypoint >= _path.size():
		_tank.set_drive(0, aim_error * 3.0)
		return
	_drive_toward(_path[_waypoint], 0.85)


func _drive_toward(destination: Vector2, throttle: float) -> void:
	var heading := (destination - _tank.global_position).angle()
	var error := wrapf(heading - _tank.global_rotation, -PI, PI)
	_tank.set_drive(throttle if absf(error) < 0.35 else 0.0, error * 3.0)


func _watch_progress(delta: float) -> void:
	if _tank.global_position.distance_squared_to(_progress_origin) >= PROGRESS_DISTANCE * PROGRESS_DISTANCE:
		_reset_progress()
		return
	if _reposition == Vector2.INF and _target == _progress_target:
		if int(_target.get("health")) < _progress_target_health:
			_reset_progress()
			return
	if _target != _progress_target:
		_progress_target = _target
		_progress_target_health = int(_target.get("health"))
	_progress_left -= delta
	if _progress_left <= 0.0:
		_reposition = _find_reposition_point()
		_reset_progress()


func _reset_progress() -> void:
	_progress_origin = _tank.global_position
	_progress_target = _target
	_progress_target_health = 0 if _target == null else int(_target.get("health"))
	_progress_left = randf_range(2.2, 2.8)


func _find_reposition_point() -> Vector2:
	var origin := _tank.global_position
	var away := origin.direction_to(_target.global_position) * -1.0
	var best_point := Vector2.INF
	var best_score := INF
	for point_id in _routes.get_point_ids():
		var point := _routes.get_point_position(point_id)
		var offset := point - origin
		var distance := offset.length()
		if distance < PROGRESS_DISTANCE or distance > 170.0:
			continue
		var score := distance - offset.normalized().dot(away) * 65.0
		if score < best_score and not _tank.test_move(_tank.global_transform, offset):
			best_score = score
			best_point = point
	return best_point


func _plan_route(opponents: Array) -> void:
	_refresh_left = TARGET_REFRESH
	_target = null
	var nearest := INF
	for opponent in opponents:
		if opponent == _tank or opponent.get("health") == 0:
			continue
		var distance := _tank.global_position.distance_squared_to(opponent.global_position)
		if distance < nearest:
			nearest = distance
			_target = opponent
	_path.clear()
	_waypoint = 0
	if _target == null:
		return

	var origin := _tank.global_position
	var destination := _target.global_position
	if _maze.can_drive_between(origin, destination):
		_path.append(destination)
		return
	var start := _routes.get_closest_point(origin)
	var goal := _routes.get_closest_point(destination)
	_path = _routes.get_point_path(start, goal)
	if _path.size() > 1 and _maze.can_drive_between(origin, _path[1]):
		_waypoint = 1


func _has_clear_shot(end: Vector2) -> bool:
	var origin := _tank.global_position
	if origin.distance_squared_to(end) > SHOT_RANGE * SHOT_RANGE:
		return false
	var space := _tank.get_world_2d().direct_space_state
	var ray := PhysicsRayQueryParameters2D.create(origin, end, 3, [_tank.get_rid()])
	var hit := space.intersect_ray(ray)
	if hit.get("collider") != _target:
		return false

	# The real projectile starts at the hull and has to clear the muzzle as well.
	var contact: Vector2 = hit["position"]
	var sweep := PhysicsShapeQueryParameters2D.new()
	sweep.shape = _shot_shape
	sweep.transform = Transform2D(0.0, origin)
	sweep.motion = contact - origin
	sweep.collision_mask = ray.collision_mask
	sweep.exclude = [_tank.get_rid(), _target.get_rid()]
	var travel := space.cast_motion(sweep)
	return travel[0] >= 1.0
