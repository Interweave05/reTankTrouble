extends RefCounted

const DEFAULTS := {
	"health": 3, "rounds": 3,
	"random_maze": false, "open_field": false, "map_density": 1, "symmetric": false, "map_seed": 0,
	"seconds": 180, "protection": 0,
	"ammo": 0, "active_limit": 0,
	"bounces": 2, "lifetime": 3.0,
	"cooldown": 0.35, "self_damage": true,
	"team_damage": false,
}

# 最小值、最大值、步长。菜单与网络接收端共用同一份边界。
const RANGES := {
	"map_seed": [0, 2147483647, 1],
	"health": [1, 10, 1], "rounds": [1, 15, 1], "map_density": [0, 2, 1],
	"seconds": [0, 600, 1], "protection": [0, 3, 1],
	"ammo": [0, 999, 1], "active_limit": [0, 10, 1],
	"bounces": [0, 5, 1], "lifetime": [1.0, 10.0, 0.5], "cooldown": [0.1, 2.0, 0.05],
}


# 消除逐帧减法的浮点尾差，让冷却和弹丸寿命在设定帧结束。
static func tick_timer(remaining: float, delta: float) -> float:
	var next := remaining - delta
	return 0.0 if next < 1.0e-9 else next


static func normalize(input: Dictionary) -> Dictionary:
	var rules := DEFAULTS.duplicate()
	for key in DEFAULTS:
		var value = input.get(key)
		if typeof(DEFAULTS[key]) == TYPE_BOOL:
			if typeof(value) == TYPE_BOOL:
				rules[key] = value
		elif typeof(value) in [TYPE_INT, TYPE_FLOAT] and is_finite(value):
			var limits: Array = RANGES[key]
			var number := snappedf(clampf(value, limits[0], limits[1]), limits[2])
			if typeof(DEFAULTS[key]) == TYPE_INT:
				rules[key] = roundi(number)
			else:
				rules[key] = snappedf(number, 0.001)
	if rules.seconds > 0:
		rules.protection = mini(rules.protection, rules.seconds - 1)
	return rules
