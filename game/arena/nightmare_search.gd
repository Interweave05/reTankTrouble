extends RefCounted

const Danger := preload("res://arena/nightmare_danger.gd")
const PROFILE := "user://nightmare_v1.json"
const LIMITS := {
	"danger": Vector2(0.6, 1.6),
	"attack": Vector2(0.65, 1.5),
	"progress": Vector2(0.65, 1.5),
	"aim": Vector2(0.6, 1.6),
	"spacing": Vector2(0.7, 1.3),
}
const ELITES := 4
const ACTIONS := [
	Vector2.ZERO, Vector2.LEFT, Vector2.RIGHT, Vector2.UP, Vector2.DOWN,
	Vector2(-1, -1), Vector2(-1, 1), Vector2(1, -1), Vector2(1, 1),
]

var elapsed := 0.0
var fire := false
var _best := PackedVector2Array()
var _pool: Array[Dictionary] = []


static func load_weights() -> Dictionary:
	var defaults := {
		"danger": 0.702,
		"attack": 1.345,
		"progress": 1.021,
		"aim": 1.295,
		"spacing": 1.071,
	}
	if not FileAccess.file_exists(PROFILE):
		return defaults
	var data = JSON.parse_string(FileAccess.get_file_as_string(PROFILE))
	if not data is Dictionary:
		return defaults
	for key in LIMITS:
		var value = data.get(key)
		var bounds: Vector2 = LIMITS[key]
		if typeof(value) not in [TYPE_FLOAT, TYPE_INT] or not is_finite(value):
			return defaults
		if value < bounds.x or value > bounds.y:
			return defaults
	return data


func reset() -> void:
	_best.clear()
	elapsed = 0.0


func choose(suggested: Vector2, rng: RandomNumberGenerator, evaluate: Callable, current: Vector2, deadline_usec: int = 0) -> Vector2:
	_pool.clear()
	if not _best.is_empty():
		var shift := mini(Danger.STEPS, floori(elapsed / Danger.DT))
		elapsed = fmod(elapsed, Danger.DT)
		if shift < Danger.STEPS:
			var shifted := _best.slice(shift)
			while shifted.size() < Danger.STEPS:
				shifted.append(suggested)
			_consider(shifted, evaluate)
	# 每轮保留基础动作，便于及时规避新出现的来弹。
	var base := PackedVector2Array()
	base.resize(Danger.STEPS)
	base.fill(suggested)
	_consider(base, evaluate)
	var actions := ACTIONS.duplicate()
	if not actions.has(current):
		actions.append(current)
	for action: Vector2 in actions:
		if action != suggested:
			var plan := base.duplicate()
			for i in range(4):
				plan[i] = action
			_consider(plan, evaluate)

	for generation in range(2):
		var parents := _pool.duplicate()
		for child in range(6):
			if deadline_usec > 0 and Time.get_ticks_usec() >= deadline_usec:
				break
			var sequence: PackedVector2Array = parents[rng.randi_range(0, ELITES - 1)].plan.duplicate()
			var donor: PackedVector2Array = parents[rng.randi_range(0, ELITES - 1)].plan
			var cut := rng.randi_range(2, Danger.STEPS - 2)
			for i in range(cut, Danger.STEPS):
				sequence[i] = donor[i]
			var start := 0 if child < 2 else rng.randi_range(1, Danger.STEPS - 2)
			var action: Vector2 = ACTIONS[rng.randi_range(0, ACTIONS.size() - 1)]
			for i in range(start, mini(Danger.STEPS, start + rng.randi_range(2, 5))):
				sequence[i] = action
			_consider(sequence, evaluate)
	_best = _pool[0].plan
	fire = _pool[0].fire
	return _best[0]


# 只对首轮留下的完整计划做双边推演，下一帧从复评后的优胜计划继续搜索。
func refine(evaluate: Callable) -> Vector2:
	var best_score := -INF
	for entry in _pool:
		var score: float = entry.score + evaluate.call(entry.plan, entry.fire)
		if score > best_score:
			best_score = score
			_best = entry.plan
			fire = entry.fire
	return _best[0]


func _consider(plan: PackedVector2Array, evaluate: Callable) -> void:
	for entry in _pool:
		if entry.plan == plan:
			return
	var result: Vector2 = evaluate.call(plan)
	var index := 0
	while index < _pool.size() and _pool[index].score >= result.x:
		index += 1
	if index < ELITES:
		_pool.insert(index, {"plan": plan, "score": result.x, "fire": result.y > 0.0})
		if _pool.size() > ELITES:
			_pool.pop_back()
