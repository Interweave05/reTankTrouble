extends RefCounted

const LocalRoster := preload("res://arena/local_roster.gd")


static func start_if_requested() -> void:
	if not _has_user_arg("--rl-training"):
		return
	var controls := PackedInt32Array([0, 0, 0, 0])
	var rl_slots := _rl_int_list_arg("--rl-slots")
	if rl_slots.is_empty():
		rl_slots.append(0)
	for slot in rl_slots:
		if slot >= 0 and slot < LocalRoster.TEAM_NAMES.size():
			controls[slot] = LocalRoster.ControlMode.RL
	var ai_raw := _rl_string_arg("--rl-ai-slots", "")
	var ai_slots := _rl_int_list_arg("--rl-ai-slots")
	if ai_raw.is_empty():
		for candidate in range(LocalRoster.TEAM_NAMES.size()):
			if not rl_slots.has(candidate):
				ai_slots.append(candidate)
	for slot in ai_slots:
		if slot >= 0 and slot < LocalRoster.TEAM_NAMES.size() and controls[slot] == 0:
			controls[slot] = LocalRoster.ControlMode.AI
	var teams := PackedInt32Array([0, 0, 0, 0])
	var alliance_raw := _rl_string_arg("--rl-alliances", "")
	if not alliance_raw.is_empty():
		var alliances := _rl_int_list_arg("--rl-alliances")
		for slot in range(mini(alliances.size(), teams.size())):
			teams[slot] = clampi(alliances[slot], 0, LocalRoster.ALLIANCE_NAMES.size() - 1)
	else:
		for slot in ai_slots:
			if slot >= 0 and slot < teams.size():
				teams[slot] = 1
	if LocalRoster.team_selection_error(controls, teams) != "":
		push_warning("强化学习训练启动参数无效：%s" % LocalRoster.team_selection_error(controls, teams))
		return
	GameSession.start_local(
		clampi(_rl_int_arg("--rl-health", 3), 1, 10),
		1,
		_rl_bool_arg("--rl-random-maze", true),
		clampi(_rl_int_arg("--rl-density", 1), 0, 2),
		_rl_bool_arg("--rl-team-damage", true),
		controls, teams, true,
		clampf(_rl_float_arg("--rl-speed", 1.0), 1.0, GameSession.MAX_RL_TIME_SCALE),
		clampi(_rl_int_arg("--rl-parallel-games", 1), 1, GameSession.MAX_RL_PARALLEL_GAMES),
	)

static func _has_user_arg(name: String) -> bool:
	return OS.get_cmdline_user_args().has(name)


static func _rl_string_arg(name: String, fallback: String) -> String:
	var prefix := name + "="
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(prefix):
			return argument.substr(prefix.length())
	return fallback


static func _rl_int_arg(name: String, fallback: int) -> int:
	var raw := _rl_string_arg(name, "")
	return int(raw) if raw.is_valid_int() else fallback


static func _rl_float_arg(name: String, fallback: float) -> float:
	var raw := _rl_string_arg(name, "")
	return raw.to_float() if raw.is_valid_float() else fallback


static func _rl_bool_arg(name: String, fallback: bool) -> bool:
	var raw := _rl_string_arg(name, "").to_lower()
	if raw.is_empty():
		return fallback
	return raw in ["1", "true", "yes", "on"]


static func _rl_int_list_arg(name: String) -> Array[int]:
	var result: Array[int] = []
	for part in _rl_string_arg(name, "").split(",", false):
		var value := part.strip_edges()
		if value.is_valid_int():
			result.append(int(value))
	return result
