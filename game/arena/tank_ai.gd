extends RefCounted

const AIM_TOLERANCE := 0.12
const TARGET_REFRESH := 1.1
const SHOT_INTERVAL := 0.62
const SHOT_RANGE := 550.0
const PROGRESS_DISTANCE := 32.0
const PROGRESS_WINDOW := 3.0
const REPOSITION_REACHED := 14.0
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
var _progress_target: CharacterBody2D
var _progress_target_health := 0
var _progress_target_distance := INF
var _best_target_distance := INF
var _progress_left := PROGRESS_WINDOW
var _reposition := Vector2.INF


func _init(tank: CharacterBody2D, maze: Maze, routes: AStar2D) -> void:
	_tank = tank
	_maze = maze
	_routes = routes
	_shot_shape.radius = Bullet.RADIUS
	_reset_progress()


func step(delta: float, opponents: Array) -> void:
	_shot_wait = maxf(0.0, _shot_wait - delta)
	if _target == null or _target.get("health") == 0:
		_plan_route(opponents)
	elif _reposition == Vector2.INF and (_path.is_empty() or _waypoint >= _path.size()):
		_refresh_left -= delta
		if _refresh_left <= 0.0:
			_plan_route(opponents)
	if _target == null:
		_tank.set_drive(0, 0)
		return

	var origin := _tank.global_position
	_watch_progress(delta)
	if _reposition != Vector2.INF:
		_follow_path()
		if origin.distance_to(_reposition) < REPOSITION_REACHED:
			_reposition = Vector2.INF
			_reset_progress()
			_plan_route(opponents)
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
				var arena := _tank.get_parent()
				if arena.has_method("request_tank_fire") and bool(arena.call("request_tank_fire", _tank)):
					_shot_wait = SHOT_INTERVAL
		return

	_follow_path()


func _follow_path() -> void:
	var origin := _tank.global_position
	while _waypoint < _path.size() and origin.distance_to(_path[_waypoint]) < REPOSITION_REACHED:
		_waypoint += 1
	if _waypoint >= _path.size():
		_tank.set_drive(0, 0)
		return
	_drive_toward(_path[_waypoint], 0.85)


func _drive_toward(destination: Vector2, throttle: float) -> void:
	var heading := (destination - _tank.global_position).angle()
	var error := wrapf(heading - _tank.global_rotation, -PI, PI)
	_tank.set_drive(throttle if absf(error) < 0.35 else 0.0, error * 3.0)


func _watch_progress(delta: float) -> void:
	if _target != _progress_target:
		_reset_progress()
		return
	if int(_target.get("health")) < _progress_target_health:
		_reset_progress()
		return
	var distance := _tank.global_position.distance_to(_target.global_position)
	_best_target_distance = minf(_best_target_distance, distance)
	if _reposition != Vector2.INF:
		return
	_progress_left -= delta
	if _progress_left <= 0.0:
		if _progress_target_distance - _best_target_distance < PROGRESS_DISTANCE:
			_choose_attack_position()
		_reset_progress()


func _reset_progress() -> void:
	_progress_target = _target
	_progress_target_health = 0 if _target == null else int(_target.get("health"))
	_progress_target_distance = INF if _target == null else _tank.global_position.distance_to(_target.global_position)
	_best_target_distance = _progress_target_distance
	_progress_left = PROGRESS_WINDOW


func _choose_attack_position() -> void:
	var origin := _tank.global_position
	var start_id := _routes.get_closest_point(origin)
	var best_path := PackedVector2Array()
	var best_point := Vector2.INF
	var best_score := INF
	for point_id in _routes.get_point_ids():
		var point := _routes.get_point_position(point_id)
		if point.distance_to(origin) < REPOSITION_REACHED or point.distance_to(_target.global_position) < 80.0:
			continue
		var route := _routes.get_point_path(start_id, point_id)
		if route.size() < 2:
			continue
		var path_length := 0.0
		for index in range(1, route.size()):
			path_length += route[index - 1].distance_to(route[index])
		var score := path_length + point.distance_to(_target.global_position) * 0.22
		if _has_clear_shot_from(point, _target.global_position):
			score -= 120.0
		score += randf() * 12.0
		if score < best_score:
			best_score = score
			best_point = point
			best_path = route
	if best_point == Vector2.INF:
		return
	_reposition = best_point
	_path = best_path
	_waypoint = 1


func _plan_route(opponents: Array) -> void:
	var previous_target := _target
	_refresh_left = TARGET_REFRESH
	_target = null
	var nearest := INF
	for opponent in opponents:
		if opponent == _tank or opponent.get("health") == 0:
			continue
		if int(opponent.get("alliance")) == int(_tank.get("alliance")):
			continue
		var distance := _tank.global_position.distance_squared_to(opponent.global_position)
		if distance < nearest:
			nearest = distance
			_target = opponent
	_path.clear()
	_waypoint = 0
	if _target == null:
		if previous_target != null:
			_reset_progress()
		return
	if _target != previous_target:
		_reset_progress()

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
	return _has_clear_shot_from(_tank.global_position, end)


func _has_clear_shot_from(origin: Vector2, end: Vector2) -> bool:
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
