extends SceneTree

var options := {"pairs": 6, "trials": 10, "seconds": 30, "seed": 1820}
var apply := false
var rng := RandomNumberGenerator.new()
var search
var session
var roster


func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg == "--apply":
			apply = true
			continue
		var parts := arg.trim_prefix("--").split("=", true, 1)
		if parts.size() != 2 or not options.has(parts[0]) or not parts[1].is_valid_int() or int(parts[1]) <= 0:
			printerr("参数错误 ", arg, "，请使用 --pairs=N --trials=N --seconds=N --seed=N [--apply]")
			quit(2)
			return
		options[parts[0]] = int(parts[1])
	var socket := TCPServer.new()
	if socket.listen(0, "127.0.0.1") != OK:
		quit(2)
		return
	OS.set_environment("TANK_AGENT_BIND", "127.0.0.1")
	OS.set_environment("TANK_AGENT_PORT", str(socket.get_local_port()))
	socket.stop()
	run.call_deferred()


func run() -> void:
	session = root.get_node("GameSession")
	roster = load("res://arena/local_roster.gd")
	search = load("res://arena/nightmare_search.gd")
	rng.seed = options.seed
	var baseline: Dictionary = search.load_weights()
	var best := baseline
	var record := await evaluate("基准", best, options.seed)
	for trial in range(options.trials):
		var candidate := best.duplicate()
		var radius := lerpf(0.42, 0.1, float(trial) / maxi(1, options.trials - 1))
		for key in search.LIMITS:
			var bounds: Vector2 = search.LIMITS[key]
			var value: float = best[key] + rng.randf_range(-radius, radius)
			candidate[key] = clampf(snappedf(value, 0.001), bounds.x, bounds.y)
		var result := await evaluate("候选 %d" % (trial + 1), candidate, options.seed)
		if improved(result, record):
			best = candidate
			record = result
	if best == baseline:
		print("搜索未超过基准，保留原参数。")
		quit()
		return
	var holdout: int = options.seed + options.pairs
	var reference := await evaluate("复核基准", baseline, holdout)
	var final_result := await evaluate("复核候选", best, holdout)
	if not improved(final_result, reference):
		print("复核未通过，保留原参数。")
	elif not apply:
		print("复核通过。加 --apply 运行可自动保存通过复核的参数。")
	elif not save_profile(best):
		printerr("参数写入失败")
		quit(1)
		return
	else:
		print("已保存 ", ProjectSettings.globalize_path(search.PROFILE))
	quit()


func improved(candidate: Dictionary, baseline: Dictionary) -> bool:
	return candidate.wins >= baseline.wins and candidate.losses <= baseline.losses and candidate.score > baseline.score


func evaluate(label: String, weights: Dictionary, first_seed: int) -> Dictionary:
	var result := {"wins": 0, "losses": 0, "timeouts": 0, "hp_diff": 0, "score": 0}
	for pair in range(options.pairs):
		for slot in range(2):
			var modes := PackedInt32Array([roster.ControlMode.AI_CRAZY, roster.ControlMode.AI_CRAZY, 0, 0])
			modes[slot] = roster.ControlMode.AI_NIGHTMARE
			session.start_local(3, 1, true, pair % 3, true, modes, roster.default_teams())
			session.maze_seed = first_seed + pair
			await scene_changed
			current_scene._bots[slot].weights = weights
			for side in range(2):
				current_scene._bots[side]._rng.seed = 2 * session.maze_seed + side
			await physics_frame
			for tick in range(options.seconds * Engine.physics_ticks_per_second):
				await physics_frame
				if current_scene._round_finished:
					break
			if not current_scene._round_finished:
				result.timeouts += 1
			result.wins += session.match_score[slot]
			result.losses += session.match_score[1 - slot]
			var cars: Array = current_scene._team_tanks
			result.hp_diff += cars[slot].health - cars[1 - slot].health
	result.score = (result.wins - result.losses) * (12 * options.pairs + 1) + result.hp_diff
	print(label, " ", result, " ", weights)
	return result


func save_profile(weights: Dictionary) -> bool:
	var path := ProjectSettings.globalize_path(search.PROFILE)
	var temp := path + ".%d.tmp" % OS.get_process_id()
	var file := FileAccess.open(temp, FileAccess.WRITE)
	if file == null:
		return false
	var payload := JSON.stringify(weights, "", true, true)
	file.store_string(payload)
	file.close()
	if FileAccess.get_file_as_string(temp) == payload and DirAccess.rename_absolute(temp, path) == OK:
		return true
	DirAccess.remove_absolute(temp)
	return false
