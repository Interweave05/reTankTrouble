extends CanvasLayer

signal next_round_requested

const LocalRoster := preload("res://arena/local_roster.gd")
const TankPortrait := preload("res://arena/tank_portrait.gd")
const SUMMARY_ROWS := ["统计项目", "移动距离", "发射弹丸", "命中弹丸", "命中率", "造成伤害", "墙面反弹"]

@onready var guide: Panel = $Guide
@onready var _advance: Button = $RoundResult/Card/Advance
@onready var _card: Panel = $RoundResult/Card
@onready var _summary: GridContainer = $RoundResult/Card/Summary
@onready var _vote_status: RichTextLabel = $RoundResult/Card/VoteStatus

var _online_match := false
var _series_finished := false
var _teams: Array[int] = []
var _local_team_labels: Dictionary[int, Label] = {}


func _ready() -> void:
	get_viewport().size_changed.connect(_center_hud)
	_center_hud()
	$Help.pressed.connect(toggle_guide)
	$Guide/Close.pressed.connect(toggle_guide)
	_advance.pressed.connect(func(): next_round_requested.emit())


func _center_hud() -> void:
	var viewport_size := get_viewport().get_visible_rect().size
	offset = (viewport_size - Vector2(get_window().content_scale_size)) * 0.5


func set_context(online: bool, host: bool, address: String) -> void:
	_online_match = online
	if online and host:
		$HostAddress.text = "主机 IP   " + address
		$HostAddress.show()
	if online:
		var team := "绿方" if host else "红方"
		_set_guide("你操控%s。\nW / S 前进和后退，A / D 转向，空格开火。" % team,
			"R    确认下一局或重赛（双方均需确认）")


func set_roster(teams: Array[int], controls: PackedInt32Array) -> void:
	_teams.clear()
	for team in LocalRoster.DISPLAY_ORDER:
		if teams.has(team):
			_teams.append(team)
	_build_summary_table()
	if _online_match:
		return
	var scoreboard: Panel = $Scoreboard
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
	var guide_lines := PackedStringArray()
	for team in teams:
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

		var label := Label.new()
		label.add_theme_color_override("font_color", LocalRoster.TEXT_COLORS[team])
		label.add_theme_font_size_override("font_size", 15)
		label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		label.custom_minimum_size = Vector2(130, 0)
		team_box.add_child(label)
		_local_team_labels[team] = label
		var guide: String = LocalRoster.CONTROL_GUIDES[controls[team]]
		guide_lines.append("%s  %s" % [LocalRoster.TEAM_NAMES[team], guide] if not guide.is_empty()
			else "%s  不参赛" % LocalRoster.TEAM_NAMES[team])
	guide.size.y = 318.0
	$Guide/Body.size.y = 248.0
	_set_guide("\n".join(guide_lines), "R    下一局或重赛")


func _set_guide(controls: String, advance: String) -> void:
	$Guide/Body.text = controls + "\n\n" + advance + "\nEsc    关闭指南或返回主菜单\nF1    打开或关闭操作指南"


func set_team_status(team: int, health: int, max_health: int, score: int) -> void:
	var health_text := "血量  %d / %d" % [health, max_health]
	if not _online_match:
		_local_team_labels[team].text = "%s  %d 分\n%s" % [LocalRoster.TEAM_NAMES[team], score, health_text]
	elif team == 0:
		$Scoreboard/GreenHealth.text = health_text
		$Scoreboard/GreenScore.text = str(score)
	else:
		$Scoreboard/RedHealth.text = health_text
		$Scoreboard/RedScore.text = str(score)


func set_round(current_round: int, total_rounds: int) -> void:
	$Scoreboard/Round.text = (
		"第 %d / %d 局" % [current_round, total_rounds] if total_rounds > 0 else ""
	)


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
		$RoundResult/Card/Detail.text = _color_team_names("绿方 待确认   ·   红方 待确认")
		_advance.text = "同意%s（R）" % action
	elif series_finished:
		var scores := PackedStringArray()
		for team in _teams:
			scores.append("%s %d" % [LocalRoster.TEAM_NAMES[team], score[team]])
		$RoundResult/Card/Detail.text = _color_team_names("总比分   " + "   ·   ".join(scores))
	if series_finished:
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
	_card.offset_left = -192.0
	_card.offset_top = -84.0
	_card.offset_right = 192.0
	_card.offset_bottom = 84.0
	$RoundResult/Card/Title.position = Vector2(22, 18)
	$RoundResult/Card/Title.size = Vector2(340, 42)
	$RoundResult/Card/Detail.position = Vector2(22, 62)
	$RoundResult/Card/Detail.size = Vector2(340, 31)
	_advance.position = Vector2(72, 106)
	_advance.size = Vector2(240, 40)


func _build_summary_table() -> void:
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
				cell.text = LocalRoster.TEAM_NAMES[team]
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


func set_next_round_votes(host: bool, guest: bool, is_host: bool) -> void:
	var green_status := "已确认" if host else "待确认"
	var red_status := "已确认" if guest else "待确认"
	var votes := _color_team_names("绿方 %s   ·   红方 %s" % [green_status, red_status])
	if _series_finished:
		_vote_status.text = "重赛确认   ·   " + votes
		_vote_status.show()
	else:
		$RoundResult/Card/Detail.text = votes
	var own_vote := host if is_host else guest
	if own_vote:
		_advance.disabled = true
		_advance.text = "即将开始" if host and guest else "等待对方确认"


func guide_is_open() -> bool:
	return guide.visible


func toggle_guide() -> void:
	guide.visible = not guide.visible
