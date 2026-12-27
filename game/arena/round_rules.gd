extends RefCounted

signal ammo_changed

const LocalRoster := preload("res://arena/local_roster.gd")
const Tank := preload("res://tank/tank.gd")

var _team_tanks: Array[Tank]
var _active_teams: Array[int]
var _alliances: PackedInt32Array
var _training: bool
var _settings: Dictionary
var protection_left := 0
var blocked_fire_attempts := PackedInt32Array()
var ammo := PackedInt32Array()


func _init(tanks: Array[Tank], slots: Array[int], alliances: PackedInt32Array, training: bool, settings: Dictionary) -> void:
	_team_tanks = tanks
	_active_teams = slots
	_alliances = alliances
	_training = training
	_settings = settings
	protection_left = settings.protection
	blocked_fire_attempts.resize(tanks.size())
	ammo.resize(tanks.size())
	for slot in slots:
		ammo[slot] = settings.ammo


func ammo_remaining(tank: Tank) -> int:
	var slot := _team_tanks.find(tank)
	if not _active_teams.has(slot):
		return 0
	return ammo[slot] if _settings.ammo > 0 else -1


# -1 表示在场数量不限。已排队销毁的弹丸不占用名额。
func free_projectile_slots(tank: Tank) -> int:
	var remaining: int = _settings.active_limit
	if remaining == 0:
		return -1
	for shot in tank.get_tree().get_nodes_in_group("projectiles"):
		if not shot.is_queued_for_deletion() and shot.get_shooter() == tank:
			remaining -= 1
			if remaining == 0:
				break
	return remaining


func _ready_to_fire(slot: int) -> bool:
	if not _active_teams.has(slot):
		return false
	var tank := _team_tanks[slot]
	return protection_left <= 0 and tank.health > 0 and tank.get_fire_cooldown() <= 0.0 \
			and free_projectile_slots(tank) != 0


func can_fire(slot: int) -> bool:
	return _ready_to_fire(slot) and (_settings.ammo == 0 or ammo[slot] > 0)


func try_fire(tank: Tank, angle := INF) -> bool:
	var slot := _team_tanks.find(tank)
	if not _ready_to_fire(slot):
		return false
	if _settings.ammo > 0 and ammo[slot] <= 0:
		blocked_fire_attempts[slot] += 1
		return false
	if not tank.try_fire(_training, angle):
		return false
	if _settings.ammo > 0:
		ammo[slot] -= 1
		if not _training:
			ammo_changed.emit()
	return true


func can_damage(shooter: Object, target: Object) -> bool:
	var source_tank := shooter as Tank
	var target_tank := target as Tank
	if source_tank == null or target_tank == null:
		return true
	if protection_left > 0:
		return false
	if source_tank == target_tank:
		return _settings.self_damage
	if source_tank.alliance == target_tank.alliance:
		return _settings.team_damage
	return true


func living_alliances() -> Array[int]:
	var living: Array[int] = []
	for slot in _active_teams:
		if _team_tanks[slot].health > 0 and not living.has(_alliances[slot]):
			living.append(_alliances[slot])
	return living


func round_over(tree: SceneTree) -> bool:
	if living_alliances().size() <= 1:
		return true
	if _settings.ammo == 0:
		return false
	for slot in _active_teams:
		if _team_tanks[slot].health > 0 and ammo[slot] > 0:
			return false
	for projectile: Node in tree.get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			return false
	return true


func settle_round(timed_out := false) -> String:
	var living := living_alliances()
	var winner := living[0] if living.size() == 1 else -1
	var result := "本局平局" if winner < 0 else "%s赢得本局" % LocalRoster.ALLIANCE_NAMES[winner]
	if timed_out and living.size() > 1:
		result = "本局超时，平局"
	elif living.size() > 1 and not _training:
		result = "备弹耗尽，本局平局"
	if not GameSession.series_active:
		return result
	var score := GameSession.match_score
	if winner >= 0:
		score[winner] += 1
		GameSession.match_score = score
	if _training or GameSession.match_round < GameSession.match_rules.rounds:
		return result
	var occupied: Array[int] = []
	for team in _active_teams:
		if not occupied.has(_alliances[team]):
			occupied.append(_alliances[team])
	var leader := -1
	var best := -1
	for alliance in occupied:
		var current := score[alliance]
		if current > best:
			best = current
			leader = alliance
		elif current == best:
			leader = -1
	return "总比分打平" if leader == -1 else "%s赢得对战" % LocalRoster.ALLIANCE_NAMES[leader]
