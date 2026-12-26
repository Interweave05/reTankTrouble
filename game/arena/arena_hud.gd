extends CanvasLayer

signal next_round_requested

const LocalRoster := preload("res://arena/local_roster.gd")
const TankPortrait := preload("res://arena/tank_portrait.gd")
const SUMMARY_ROWS := ["统计项目", "移动距离", "发射弹丸", "命中敌方", "命中率", "对敌伤害", "墙面反弹"]

@onready var guide: Panel = $Guide
@onready var _advance: Button = $RoundResult/Card/Advance
@onready var _card: Panel = $RoundResult/Card
@onready var _summary: GridContainer = $RoundResult/Card/Summary
@onready var _vote_status: RichTextLabel = $RoundResult/Card/VoteStatus

var _online_match := false
var _series_finished := false
var _teams: Array[int] = []
var _controls := PackedInt32Array()
var _alliances := PackedInt32Array()
var _nicknames := PackedStringArray()
var _roster_row: HBoxContainer
var _local_team_labels: Dictionary[int, Label] = {}


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	get_viewport().size_changed.connect(_center_hud)
	_center_hud()
	$Help.pressed.connect(toggle_guide)
	$Guide/Close.pressed.connect(toggle_guide)
	_advance.pressed.connect(func(): next_round_requested.emit())


func _center_hud() -> void:
	var viewport_size := get_viewport().get_visible_rect().size
	offset = (viewport_size - Vector2(get_window().content_scale_size)) * 0.5


func set_context(online: bool, training := false) -> void:
	_online_match = online
	$Scoreboard.visible = not training


func set_roster(
	teams: Array[int], controls: PackedInt32Array,
	alliances: PackedInt32Array, nicknames: PackedStringArray,
) -> void:
	_teams.clear()
	for team in LocalRoster.DISPLAY_ORDER:
		if teams.has(team):
			_teams.append(team)
	_alliances = alliances.duplicate()
	_controls = controls.duplicate()
	_nicknames = nicknames.duplicate()
	_build_summary_table()
	var scoreboard: Panel = $Scoreboard
	if is_instance_valid(_roster_row):
		_roster_row.free()
	_local_team_labels.clear()
	for child in scoreboard.get_children():
		child.hide()
	$Scoreboard/Round.show()
	$Scoreboard/Status.show()
	$Scoreboard/Status.position = Vector2(10, 61)
	$Scoreboard/Status.size.x = scoreboard.size.x - 20.0

	var row := HBoxContainer.new()
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.position = Vector2(12, 18)
	row.size = Vector2(scoreboard.size.x - 24, 44)
	scoreboard.add_child(row)
	_roster_row = row
	var guide_lines := PackedStringArray()
	for team in _teams:
		var team_box := HBoxContainer.new()
		team_box.alignment = BoxContainer.ALIGNMENT_CENTER
		team_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		team_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(team_box)

		var portrait := TankPortrait.new()
		portrait.hull_color = LocalRoster.HULL_COLORS[team]
		portrait.custom_minimum_size = Vector2(65, 35)
		portrait.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		portrait.mouse_filter = Control.MOUSE_FILTER_IGNORE
		team_box.add_child(portrait)

		var labels := VBoxContainer.new()
		labels.add_theme_constant_override("separation", 0)
		labels.custom_minimum_size.x = 134.0
		labels.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		labels.mouse_filter = Control.MOUSE_FILTER_IGNORE
		team_box.add_child(labels)

		var name_label := Label.new()
		name_label.add_theme_color_override("font_color", LocalRoster.TEXT_COLORS[team])
		name_label.add_theme_font_size_override("font_size", 15)
		name_label.text = _display_name(team)
		name_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		labels.add_child(name_label)

		var status := Label.new()
		status.add_theme_color_override("font_color", Color("#30342d"))
		status.add_theme_font_size_override("font_size", 13)
		status.mouse_filter = Control.MOUSE_FILTER_IGNORE
		labels.add_child(status)
		_local_team_labels[team] = status
		if not _online_match or team == GameSession.local_slot:
			guide_lines.append("%s · %s  %s" % [
				LocalRoster.TEAM_NAMES[team], LocalRoster.ALLIANCE_NAMES[_alliances[team]],
				LocalRoster.CONTROL_GUIDES[controls[team]],
			])
	$Guide.size.y = 350.0 if not _online_match else 263.0
	$Guide/Body.size.y = $Guide.size.y - 70.0
	var advance := "R    下一局或重赛"
	if _online_match:
		advance = "R    确认下一局或重赛（所有玩家均需确认）"
	_set_guide("\n".join(guide_lines), advance)


func _display_name(slot: int) -> String:
	if not _online_match:
		return LocalRoster.TEAM_NAMES[slot]
	return _nicknames[slot]


func _set_guide(controls: String, advance: String) -> void:
	$Guide/Body.text = controls + "\n\n" + advance + "\nEsc    关闭指南或打开退出确认\nF1    打开或关闭操作指南"


func set_team_status(team: int, health: int, max_health: int, score: int, ammo: int) -> void:
	if not _local_team_labels.has(team):
		return
	if GameSession.match_rules.ammo > 0:
		_local_team_labels[team].text = "%s %d分  血%d/%d  弹%d" % [
			LocalRoster.ALLIANCE_NAMES[_alliances[team]], score, health, max_health, ammo,
		]
		return
	_local_team_labels[team].text = "%s %d分 · 血量 %d/%d" % [
		LocalRoster.ALLIANCE_NAMES[_alliances[team]], score, health, max_health,
	]


func set_round(current_round: int, total_rounds: int, seconds_left: int, protection: int) -> void:
	var title := "第 %d / %d 局" % [current_round, total_rounds] if total_rounds > 0 else ""
	if seconds_left >= 0:
		title += "    %02d:%02d" % [floori(seconds_left / 60.0), seconds_left % 60]
	if protection > 0:
		title += "    出生保护 %d 秒" % protection
	$Scoreboard/Round.text = title


func set_status(message: String) -> void:
	$Scoreboard/Status.text = message


func show_round_result(
	result: String, online: bool, series_finished: bool,
	score: Vector4i, stats: PackedFloat32Array,
) -> void:
	_series_finished = series_finished
	set_status(result)
	$RoundResult/Card/Title.text = _color_team_names(result)
	var action := "重赛" if series_finished else "下一局"
	_advance.text = "%s（R）" % action
	_advance.disabled = false
	_vote_status.hide()
	_summary.visible = series_finished
	if online:
		_advance.text = "同意%s（R）" % action
	if series_finished:
		var scores := PackedStringArray()
		var shown_alliances: Array[int] = []
		for team in _teams:
			var alliance := _alliances[team]
			if not shown_alliances.has(alliance):
				shown_alliances.append(alliance)
				scores.append("%s %d" % [LocalRoster.ALLIANCE_NAMES[alliance], score[alliance]])
		$RoundResult/Card/Detail.text = _color_team_names("总比分   " + "   ·   ".join(scores))
		_set_summary_layout()
		_fill_summary_table(stats)
	else:
		_set_round_layout()
	$RoundResult.show()


func _color_team_names(message: String) -> String:
	for team in _teams:
		var team_name: String = LocalRoster.TEAM_NAMES[team]
		var color: Color = LocalRoster.TEXT_COLORS[team]
		message = message.replace(team_name, "[color=#%s]%s[/color]" % [color.to_html(false), team_name])
	for alliance in range(LocalRoster.ALLIANCE_NAMES.size()):
		var alliance_name: String = LocalRoster.ALLIANCE_NAMES[alliance]
		message = message.replace(alliance_name, "[color=#%s]%s[/color]" % [
			LocalRoster.ALLIANCE_COLORS[alliance].to_html(false), alliance_name,
		])
	return message


func _set_summary_layout() -> void:
	_card.offset_left = -290.0
	_card.offset_top = -220.0
	_card.offset_right = 290.0
	_card.offset_bottom = 220.0
	$RoundResult/Card/Title.position = Vector2(24, 15)
	$RoundResult/Card/Title.size = Vector2(532, 42)
	$RoundResult/Card/Detail.position = Vector2(24, 58)
	$RoundResult/Card/Detail.size = Vector2(532, 24)
	_vote_status.position = Vector2(24, 83)
	_vote_status.size = Vector2(532, 22)
	_summary.position = Vector2(32, 112)
	_summary.size = Vector2(516, 220)
	_advance.position = Vector2(130, 360)
	_advance.size = Vector2(320, 42)


func _set_round_layout() -> void:
	var width := 580.0 if _online_match else 384.0
	_card.offset_left = -width * 0.5
	_card.offset_top = -84.0
	_card.offset_right = width * 0.5
	_card.offset_bottom = 84.0
	$RoundResult/Card/Title.position = Vector2(22, 18)
	$RoundResult/Card/Title.size = Vector2(width - 44.0, 42)
	$RoundResult/Card/Detail.position = Vector2(22, 62)
	$RoundResult/Card/Detail.size = Vector2(width - 44.0, 31)
	_advance.position = Vector2((width - 240.0) * 0.5, 106)
	_advance.size = Vector2(240, 40)


func _build_summary_table() -> void:
	for child in _summary.get_children():
		child.free()
	_summary.columns = _teams.size() + 1
	for row_index in range(SUMMARY_ROWS.size()):
		for column_index in range(_summary.columns):
			var cell := Label.new()
			cell.custom_minimum_size = Vector2(0, 28)
			cell.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			cell.horizontal_alignment = (
				HORIZONTAL_ALIGNMENT_LEFT if column_index == 0 else HORIZONTAL_ALIGNMENT_CENTER
			)
			cell.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
			cell.add_theme_font_size_override("font_size", 16 if row_index == 0 else 15)
			var text_color := Color("#30342d")
			if column_index == 0:
				cell.text = SUMMARY_ROWS[row_index]
			elif row_index == 0:
				var team := _teams[column_index - 1]
				cell.text = _display_name(team)
				cell.custom_minimum_size.x = 85.0
				cell.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
				text_color = LocalRoster.TEXT_COLORS[team]
			cell.add_theme_color_override("font_color", text_color)
			_summary.add_child(cell)


func _fill_summary_table(stats: PackedFloat32Array) -> void:
	for column_index in range(_teams.size()):
		var start := _teams[column_index] * GameSession.MATCH_STATS_PER_TEAM
		if start + GameSession.MATCH_STATS_PER_TEAM > stats.size():
			continue
		var rows := [
			_format_distance(stats[start]),
			str(roundi(stats[start + 1])),
			str(roundi(stats[start + 2])),
			_format_accuracy(stats[start + 2], stats[start + 1]),
			str(roundi(stats[start + 3])),
			str(roundi(stats[start + 4])),
		]
		for row_index in range(rows.size()):
			var cell: Label = _summary.get_child((row_index + 1) * _summary.columns + column_index + 1)
			cell.text = rows[row_index]


func _format_distance(distance: float) -> String:
	return "%.1f px" % distance


func _format_accuracy(hits: float, shots: float) -> String:
	var accuracy := 0.0 if shots == 0.0 else hits / shots * 100.0
	return "%d%%" % roundi(accuracy)


func set_round_countdown(seconds: int) -> void:
	if _online_match:
		return
	$RoundResult/Card/Detail.text = "%d 秒后进入下一局" % maxi(1, seconds)


func set_next_round_votes(votes: PackedInt32Array, local_slot: int) -> void:
	var vote_text := PackedStringArray()
	var all_confirmed := true
	for team in _teams:
		var mode := _controls[team]
		var automated := not LocalRoster.is_human_mode(mode)
		var confirmed := votes[team] == 1
		var status: String = LocalRoster.CONTROL_NAMES[mode] if automated else ("已确认" if confirmed else "待确认")
		vote_text.append("%s %s" % [LocalRoster.TEAM_NAMES[team], status])
		all_confirmed = all_confirmed and (automated or confirmed)
	var vote_message := _color_team_names("   ·   ".join(vote_text))
	if _series_finished:
		_vote_status.text = "重赛确认   ·   " + vote_message
		_vote_status.show()
	else:
		$RoundResult/Card/Detail.text = vote_message
	var own_vote := local_slot >= 0 and local_slot < votes.size() and votes[local_slot] == 1
	if own_vote:
		_advance.disabled = true
		_advance.text = "即将开始" if all_confirmed else "等待其他玩家确认"


func guide_is_open() -> bool:
	return guide.visible


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo or $ExitConfirm.visible:
		return
	if event.physical_keycode == KEY_F1 or (guide.visible and event.physical_keycode == KEY_ESCAPE):
		get_viewport().set_input_as_handled()
		toggle_guide()


func toggle_guide() -> void:
	guide.visible = not guide.visible
