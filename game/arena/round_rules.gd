extends RefCounted

const LocalRoster := preload("res://arena/local_roster.gd")
const Tank := preload("res://tank/tank.gd")

var _team_tanks: Array[Tank]
var _active_teams: Array[int]
var _alliances: PackedInt32Array
var _training: bool
var _team_damage: bool
var blocked_fire_attempts := PackedInt32Array()
var ammo := PackedInt32Array()


func _init(tanks: Array[Tank], slots: Array[int], alliances: PackedInt32Array, training: bool, team_damage: bool) -> void:
	_team_tanks = tanks
	_active_teams = slots
	_alliances = alliances
	_training = training
	_team_damage = team_damage
	blocked_fire_attempts.resize(tanks.size())
	ammo.resize(tanks.size())
	if training:
		for slot in slots:
			ammo[slot] = GameSession.RL_AMMO_PER_TANK


func _ready_to_fire(slot: int) -> bool:
	if not _active_teams.has(slot):
		return false
	var tank := _team_tanks[slot]
	return tank.health > 0 and tank.get_fire_cooldown() <= 0.0


func can_fire(slot: int) -> bool:
	return _ready_to_fire(slot) and (not _training or ammo[slot] > 0)


func try_fire(tank: Tank) -> bool:
	var slot := _team_tanks.find(tank)
	if not _ready_to_fire(slot):
		return false
	if _training and ammo[slot] <= 0:
		blocked_fire_attempts[slot] += 1
		return false
	if not tank.try_fire(_training):
		return false
	if _training:
		ammo[slot] -= 1
	return true


func can_damage(shooter: Object, target: Object) -> bool:
	var source_tank := shooter as Tank
	var target_tank := target as Tank
	if source_tank == null or target_tank == null:
		return true
	if source_tank == target_tank:
		return true
	if source_tank.alliance == target_tank.alliance:
		return _team_damage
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
	if not _training:
		return false
	for slot in _active_teams:
		if _team_tanks[slot].health > 0 and ammo[slot] > 0:
			return false
	for projectile: Node in tree.get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			return false
	return true


func settle_round() -> String:
	var living := living_alliances()
	var winner := living[0] if living.size() == 1 else -1
	var result := "本局平局" if winner < 0 else "%s赢得本局" % LocalRoster.ALLIANCE_NAMES[winner]
	if not GameSession.series_active:
		return result
	var score := GameSession.match_score
	if winner >= 0:
		score[winner] += 1
		GameSession.match_score = score
	if _training or GameSession.match_round < GameSession.match_rounds:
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
