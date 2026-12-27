extends Control

const Maze := preload("res://arena/maze.gd")
const MatchSettings := preload("res://arena/match_settings.gd")
const SETTINGS_PATH := "user://settings.cfg"
const RESOLUTION_CONFIRM_SECONDS := 10
const DEFAULT_RESOLUTION := Vector2i(960, 755)
const TrainingLaunch := preload("res://menu/training_launch.gd")
const WINDOW_RESOLUTIONS := [
	Vector2i(800, 600), DEFAULT_RESOLUTION, Vector2i(1024, 768),
	Vector2i(1280, 720), Vector2i(1280, 800), Vector2i(1600, 900), Vector2i(1920, 1080),
]
const LanDiscovery := preload("res://network/lan_discovery.gd")
const LocalRoster := preload("res://arena/local_roster.gd")
const TankPortrait := preload("res://arena/tank_portrait.gd")
const WALLS := [
	Vector4(42, 40, 240, 40), Vector4(42, 40, 42, 205),
	Vector4(42, 145, 180, 145), Vector4(180, 145, 180, 235),
	Vector4(42, 490, 42, 650), Vector4(42, 650, 236, 650),
	Vector4(42, 570, 192, 570), Vector4(192, 470, 192, 570),
	Vector4(724, 40, 918, 40), Vector4(918, 40, 918, 205),
	Vector4(778, 145, 918, 145), Vector4(778, 145, 778, 235),
	Vector4(918, 490, 918, 650), Vector4(724, 650, 918, 650),
	Vector4(768, 570, 918, 570), Vector4(768, 470, 768, 570),
]

@onready var home: VBoxContainer = %Home
@onready var local_setup: VBoxContainer = %LocalSetup
@onready var rl_setup: VBoxContainer = %RLSetup
@onready var rl_scroll: ScrollContainer = %RLScroll
@onready var role_scroll: ScrollContainer = %RoleScroll
@onready var role_setup: VBoxContainer = %RoleSetup
@onready var rule_grid: GridContainer = $LocalSetup/Rules
@onready var lan: VBoxContainer = %Lan
@onready var join_setup: VBoxContainer = %JoinSetup
@onready var room_list: ItemList = %RoomList
@onready var settings: VBoxContainer = %Settings
@onready var address: LineEdit = %Address
@onready var status_label: Label = %Status
@onready var fullscreen: CheckButton = %Fullscreen
@onready var resolution: OptionButton = %Resolution
@onready var resolution_dialog: ColorRect = %ResolutionConfirm
@onready var vsync: CheckButton = %Vsync
@onready var lan_interface: OptionButton = %LanInterface
@onready var settings_status: Label = %SettingsStatus
@onready var nickname: LineEdit = %Nickname
@onready var exit_confirm: ConfirmationDialog = %ExitConfirm
@onready var rl_ammo: Label = %RLAmmo

var _showing_room_rules := false
var _settings_from_online := false
var _role_types: Array[OptionButton] = []
var _role_controls: Array[OptionButton] = []
var _role_teams: Array[OptionButton] = []
var _role_seats: Array[Button] = []
var _rl_role_types: Array[OptionButton] = []
var _rl_role_controls: Array[OptionButton] = []
var _rl_role_teams: Array[OptionButton] = []
@onready var _local_rules := GameSession.local_rules.duplicate()
var _local_role_draft := PackedInt32Array()
var _local_team_draft := PackedInt32Array()
var _room_search := LanDiscovery.new()
var _confirmed_resolution_index := 0
var _previous_window_size := Vector2i.ZERO
var _resolution_deadline := 0
var _embedded_window := false


func _ready() -> void:
	# 训练加速只能由 RL 会话开启，主菜单始终以正常速度运行。
	GameSession.reset_runtime_time_scale()
	get_window().title = $Title.text
	_embedded_window = _is_embedded_window()
	get_viewport().size_changed.connect(_fit_resolution_overlay)
	_fit_resolution_overlay()
	GameSession.status_changed.connect(_update_status)
	GameSession.lobby_changed.connect(_show_lobby)
	add_child(_room_search)
	_room_search.rooms_changed.connect(_show_rooms)
	%Local.pressed.connect(_show_local_setup)
	%StartLocal.pressed.connect(_start_match)
	%LocalBack.pressed.connect(_return_home)
	%RoleBack.pressed.connect(_return_home)
	%StartRoles.pressed.connect(_start_selected_match)
	%LobbySettings.pressed.connect(_show_room_rules)
	%RLTraining.pressed.connect(_show_rl_setup)
	%StartRL.pressed.connect(_start_rl_match)
	%RLBack.pressed.connect(_return_home)
	# 与对局内的退出弹窗共用默认主题，覆盖菜单继承的浅色主题。
	exit_confirm.theme = ThemeDB.get_default_theme()
	exit_confirm.confirmed.connect(_leave_room)
	for key in MatchSettings.RANGES:
		var field := rule_grid.get_node(key) as SpinBox
		if field != null:
			var limits: Array = MatchSettings.RANGES[key]
			field.min_value = limits[0]
			field.max_value = limits[1]
			field.step = limits[2]
	rule_grid.get_node("random_maze").item_selected.connect(_update_density_option)
	rule_grid.get_node("seconds").value_changed.connect(_update_protection_limit)
	%MapPreview.draw.connect(_draw_preview)
	%ShuffleMap.pressed.connect(_shuffle_map)
	rule_grid.get_node("map_density").item_selected.connect(func(_index): %MapPreview.queue_redraw())
	rule_grid.get_node("map_seed").value_changed.connect(func(_value): %MapPreview.queue_redraw())
	%ResetRules.pressed.connect(_display_rules.bind(MatchSettings.DEFAULTS, true))
	%RLMap.item_selected.connect(_update_rl_density_option)
	_local_role_draft = GameSession.local_controls.duplicate()
	_local_team_draft = GameSession.local_teams.duplicate()
	_build_role_choices()
	_build_rl_role_choices()
	%Online.pressed.connect(func(): _show_panel(lan, %Host))
	%Options.pressed.connect(_show_settings.bind(false))
	%EditNickname.pressed.connect(_show_settings.bind(true))
	%Quit.pressed.connect(func(): get_tree().quit())
	%Host.pressed.connect(_create_room)
	%Join.pressed.connect(_show_join_setup)
	%JoinSelected.pressed.connect(_join_selected_room)
	room_list.item_selected.connect(func(_index: int): _update_join_buttons())
	room_list.item_activated.connect(func(_index: int): _join_selected_room())
	%JoinManual.pressed.connect(_join_manual)
	address.text_submitted.connect(func(_text: String): _join_manual())
	%JoinBack.pressed.connect(_return_home)
	%LanBack.pressed.connect(_return_home)
	%SettingsBack.pressed.connect(_return_home)
	_load_settings()
	fullscreen.toggled.connect(_save_settings.unbind(1))
	resolution.item_selected.connect(_preview_resolution)
	%KeepResolution.pressed.connect(_confirm_resolution)
	%RestoreResolution.pressed.connect(_revert_resolution)
	vsync.toggled.connect(_save_settings.unbind(1))
	lan_interface.item_selected.connect(_save_settings.unbind(1))
	nickname.text_submitted.connect(func(_text: String): _save_settings())
	%SaveNickname.pressed.connect(_save_settings)
	set_process(false)
	%Online.disabled = OS.has_feature("web")
	%Quit.disabled = OS.has_feature("web")

	if GameSession.status.is_empty():
		_show_panel(home, %Local)
	else:
		_update_status(GameSession.status)
		_show_panel(lan, %Host)
	TrainingLaunch.start_if_requested.call_deferred()


func _draw() -> void:
	for wall: Vector4 in WALLS:
		draw_line(Vector2(wall.x, wall.y), Vector2(wall.z, wall.w), Color("#c9cbc2"), 4.0)
	draw_rect(Rect2(72, 80, 32, 22), Color("#438348"))
	draw_rect(Rect2(103, 88, 12, 5), Color("#438348"))
	draw_rect(Rect2(854, 602, 32, 22), Color("#ab3d33"))
	draw_rect(Rect2(843, 610, 12, 5), Color("#ab3d33"))


func _unhandled_key_input(event: InputEvent) -> void:
	if not event.is_action_pressed("ui_cancel") or exit_confirm.visible:
		return
	get_viewport().set_input_as_handled()
	if resolution_dialog.visible:
		_revert_resolution()
	elif not home.visible:
		_return_home()


func _show_panel(panel: Control, focus: Control) -> void:
	if join_setup.visible and panel != join_setup:
		_room_search.stop()
	home.visible = panel == home
	local_setup.visible = panel == local_setup
	rl_scroll.visible = panel == rl_setup
	rl_setup.visible = panel == rl_setup
	role_scroll.visible = panel == role_setup
	role_setup.visible = panel == role_setup
	lan.visible = panel == lan
	join_setup.visible = panel == join_setup
	settings.visible = panel == settings
	%RLTraining.visible = panel == home
	$Title.visible = panel != rl_setup and panel != local_setup
	focus.grab_focus()


func _return_home() -> void:
	if settings.visible and _settings_from_online:
		_show_panel(lan, %EditNickname)
		return
	if _showing_room_rules:
		_showing_room_rules = false
		if GameSession.in_lobby:
			_show_panel(role_setup, %LobbySettings)
		return
	if role_setup.visible:
		if GameSession.in_lobby:
			exit_confirm.dialog_text = "离开后房间将关闭，其他玩家会断开连接。" if multiplayer.is_server() \
				else "确定离开当前房间？"
			exit_confirm.popup_centered()
			exit_confirm.get_cancel_button().grab_focus()
		else:
			_show_local_setup()
		return
	if rl_setup.visible:
		_show_panel(home, %RLTraining)
		return
	if join_setup.visible:
		GameSession.close_room()
		_show_panel(lan, %Join)
		return
	if lan.visible:
		GameSession.close_room()
	_show_panel(home, %Local)


func _show_settings(from_online: bool) -> void:
	_settings_from_online = from_online
	_refresh_interfaces()
	_show_panel(settings, nickname)


func _show_rl_setup() -> void:
	GameSession.reset_runtime_time_scale()
	rl_ammo.text = "%d 发/车/局" % GameSession.RL_AMMO_PER_TANK
	%RLHealth.value = GameSession.rl_health
	%RLMap.select(1 if GameSession.rl_random_maze else 0)
	%RLDensity.select(GameSession.rl_map_density)
	%RLTeamDamage.set_pressed_no_signal(GameSession.rl_team_damage)
	%RLSpeed.select(maxi(0, %RLSpeed.get_item_index(roundi(GameSession.rl_time_scale))))
	%RLParallelGames.select(maxi(0, %RLParallelGames.get_item_index(GameSession.rl_parallel_games)))
	_update_rl_density_option(%RLMap.selected)
	for row in range(_rl_role_types.size()):
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		_set_rl_role_card(row, GameSession.rl_controls[slot], GameSession.rl_teams[slot])
	_update_rl_role_choices()
	_show_panel(rl_setup, _rl_role_types[0])


func _create_room() -> void:
	GameSession.host()


func _leave_room() -> void:
	if GameSession.in_lobby:
		var focus: Control = %Host if multiplayer.is_server() else %Join
		GameSession.close_room()
		_show_panel(lan, focus)


func _show_local_setup() -> void:
	_showing_room_rules = false
	%SetupTitle.text = "本地对局设置"
	%StartLocal.text = "下一步：选择角色"
	%StartLocal.show()
	%LocalBack.text = "返回"
	_display_rules(_local_rules, true)
	_show_panel(local_setup, %StartLocal)


func _show_room_rules() -> void:
	_showing_room_rules = true
	var host := multiplayer.is_server()
	%SetupTitle.text = "房间对局设置"
	%StartLocal.text = "保存设置"
	%StartLocal.visible = host
	%LocalBack.text = "返回房间"
	_load_room_rules()
	_show_panel(local_setup, %StartLocal if host else %LocalBack)


func _load_room_rules() -> void:
	_display_rules(GameSession.match_rules, multiplayer.is_server())


func _display_rules(rules: Dictionary, editable: bool) -> void:
	%ResetRules.disabled = not editable
	rule_grid.get_node("map_seed").min_value = 0
	for key in MatchSettings.DEFAULTS:
		if key in ["symmetric", "open_field"]:
			continue
		var field := rule_grid.get_node(key)
		if field is SpinBox:
			field.editable = editable
			field.value = rules[key]
		elif field is OptionButton:
			field.disabled = not editable
			field.select(int(rules[key]))
		elif field is CheckButton:
			field.disabled = not editable
			field.set_pressed_no_signal(rules[key])
	if rules.open_field:
		rule_grid.get_node("random_maze").select(3)
	elif rules.random_maze and rules.symmetric:
		rule_grid.get_node("random_maze").select(2)
	_update_density_option(rule_grid.get_node("random_maze").selected)


func _start_match() -> void:
	var rules := {}
	for key in MatchSettings.DEFAULTS:
		if key in ["symmetric", "open_field"]:
			continue
		var field := rule_grid.get_node(key)
		if field is SpinBox:
			field.apply()
			rules[key] = field.value
		elif field is OptionButton:
			if key == "random_maze":
				rules[key] = field.selected > 0 and field.selected < 3
				rules.symmetric = field.selected == 2
				rules.open_field = field.selected == 3
			else:
				rules[key] = field.selected
		elif field is CheckButton:
			rules[key] = field.button_pressed
	if _showing_room_rules:
		GameSession.set_lobby_rules(rules)
		_return_home()
		return
	_local_rules = MatchSettings.normalize(rules)
	%RoleSetupTitle.text = "选择角色与队伍"
	_configure_role_type_options()
	%StartRoles.text = "开始对战"
	%StartRoles.show()
	%LobbySettings.hide()
	%LobbyTeamSizes.hide()
	%RoleBack.text = "返回对局设置"
	for row in range(_role_types.size()):
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		_set_role_card(row, _local_role_draft[slot], _local_team_draft[slot])
		var role := _role_types[row]
		role.disabled = false
		role.show()
		_role_seats[row].hide()
	_update_role_choices()
	_show_panel(role_setup, _role_types[0])


func _build_role_choices() -> void:
	for team in LocalRoster.DISPLAY_ORDER:
		var card := VBoxContainer.new()
		card.custom_minimum_size = Vector2(198, 0)
		card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		card.add_theme_constant_override("separation", 4)
		%RoleRows.add_child(card)

		var portrait := TankPortrait.new()
		portrait.hull_color = LocalRoster.HULL_COLORS[team]
		portrait.custom_minimum_size = Vector2(128, 54)
		portrait.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		portrait.mouse_filter = Control.MOUSE_FILTER_IGNORE
		card.add_child(portrait)
		var name_label := Label.new()
		name_label.text = LocalRoster.TEAM_NAMES[team]
		name_label.custom_minimum_size.y = 24.0
		name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		name_label.add_theme_color_override("font_color", LocalRoster.TEXT_COLORS[team])
		card.add_child(name_label)

		var role := OptionButton.new()
		role.custom_minimum_size = Vector2(0, 36)
		role.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_populate_role_type_options(role)
		card.add_child(role)
		_role_types.append(role)

		var seat := Button.new()
		seat.custom_minimum_size.y = 36.0
		seat.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		seat.add_theme_color_override("font_disabled_color", LocalRoster.TEXT_COLORS[team])
		seat.add_theme_stylebox_override("disabled", get_theme_stylebox("normal", "Button"))
		seat.hide()
		seat.pressed.connect(_choose_lobby_seat.bind(_role_seats.size()))
		card.add_child(seat)
		_role_seats.append(seat)

		var alliance := OptionButton.new()
		alliance.custom_minimum_size = Vector2(0, 36)
		alliance.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		for alliance_index in range(LocalRoster.ALLIANCE_NAMES.size()):
			alliance.add_item(LocalRoster.ALLIANCE_NAMES[alliance_index], alliance_index)
		alliance.tooltip_text = "所属队伍"
		card.add_child(alliance)
		_role_teams.append(alliance)

		var controls := OptionButton.new()
		controls.custom_minimum_size = Vector2(0, 36)
		controls.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		for mode in LocalRoster.PLAYER_MODES:
			controls.add_item(LocalRoster.CONTROL_NAMES[mode], mode)
		card.add_child(controls)
		_role_controls.append(controls)

		var row := _role_types.size() - 1
		role.item_selected.connect(_role_type_changed.bind(row))
		alliance.item_selected.connect(_role_team_changed.bind(row))
		controls.item_selected.connect(_role_changed.bind(row))


func _build_rl_role_choices() -> void:
	for team in LocalRoster.DISPLAY_ORDER:
		var card := VBoxContainer.new()
		card.custom_minimum_size = Vector2(142, 0)
		card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		card.add_theme_constant_override("separation", 4)
		%RLRoles.add_child(card)

		var portrait := TankPortrait.new()
		portrait.hull_color = LocalRoster.HULL_COLORS[team]
		portrait.custom_minimum_size = Vector2(112, 48)
		portrait.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		portrait.mouse_filter = Control.MOUSE_FILTER_IGNORE
		card.add_child(portrait)

		var name_label := Label.new()
		name_label.text = LocalRoster.TEAM_NAMES[team]
		name_label.custom_minimum_size.y = 22.0
		name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		name_label.add_theme_color_override("font_color", LocalRoster.TEXT_COLORS[team])
		card.add_child(name_label)

		var role := OptionButton.new()
		role.custom_minimum_size = Vector2(0, 34)
		role.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		role.add_item("空位", LocalRoster.ControlMode.EMPTY)
		role.add_item("内置 AI", LocalRoster.ControlMode.AI)
		role.add_item("强化学习", LocalRoster.ControlMode.RL)
		role.add_item("玩家", LocalRoster.ControlMode.WASD)
		card.add_child(role)
		_rl_role_types.append(role)

		var controls := OptionButton.new()
		controls.custom_minimum_size = Vector2(0, 34)
		controls.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		for mode in LocalRoster.PLAYER_MODES:
			controls.add_item(LocalRoster.CONTROL_NAMES[mode], mode)
		card.add_child(controls)
		_rl_role_controls.append(controls)

		var alliance := OptionButton.new()
		alliance.custom_minimum_size = Vector2(0, 34)
		alliance.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		for alliance_index in range(LocalRoster.ALLIANCE_NAMES.size()):
			alliance.add_item(LocalRoster.ALLIANCE_NAMES[alliance_index], alliance_index)
		alliance.tooltip_text = "所属队伍"
		card.add_child(alliance)
		_rl_role_teams.append(alliance)

		var row := _rl_role_types.size() - 1
		role.item_selected.connect(_rl_role_changed.bind(row))
		controls.item_selected.connect(_rl_option_changed)
		alliance.item_selected.connect(_rl_option_changed)


func _set_rl_role_card(row: int, mode: int, alliance: int) -> void:
	var slot: int = LocalRoster.DISPLAY_ORDER[row]
	var role_mode := LocalRoster.ControlMode.WASD if LocalRoster.is_human_mode(mode) else mode
	_rl_role_types[row].select(maxi(0, _rl_role_types[row].get_item_index(role_mode)))
	var player_mode: int = mode
	if not LocalRoster.is_human_mode(mode):
		player_mode = LocalRoster.PREFERRED_CONTROLS[slot]
	_rl_role_controls[row].select(maxi(0, _rl_role_controls[row].get_item_index(player_mode)))
	_rl_role_teams[row].select(maxi(0, _rl_role_teams[row].get_item_index(alliance)))
	_refresh_rl_role_card(row)


func _rl_role_changed(_index: int, row: int) -> void:
	_refresh_rl_role_card(row)


func _rl_option_changed(_index: int) -> void:
	_update_rl_role_choices()


func _refresh_rl_role_card(row: int) -> void:
	var mode := _rl_role_types[row].get_selected_id()
	_rl_role_controls[row].visible = LocalRoster.is_human_mode(mode)
	_rl_role_controls[row].disabled = not LocalRoster.is_human_mode(mode)
	_rl_role_teams[row].visible = mode != LocalRoster.ControlMode.EMPTY
	_update_rl_role_choices()


func _rl_selected_controls() -> PackedInt32Array:
	var controls := PackedInt32Array([0, 0, 0, 0])
	for row in range(_rl_role_types.size()):
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		var mode := _rl_role_types[row].get_selected_id()
		controls[slot] = _rl_role_controls[row].get_selected_id() if LocalRoster.is_human_mode(mode) else mode
	return controls


func _rl_selected_teams() -> PackedInt32Array:
	var teams := PackedInt32Array([0, 1, 2, 3])
	for row in range(_rl_role_teams.size()):
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		teams[slot] = _rl_role_teams[row].get_selected_id()
	return teams


func _update_rl_density_option(map_index: int) -> void:
	%RLDensity.disabled = map_index == 0


func _update_rl_role_choices() -> void:
	var controls := _rl_selected_controls()
	var teams := _rl_selected_teams()
	var rl_count := 0
	for mode in controls:
		if mode == LocalRoster.ControlMode.RL:
			rl_count += 1
	var message := ""
	if rl_count == 0:
		message = "至少将一个角色设为强化学习。"
	else:
		message = LocalRoster.team_selection_error(controls, teams)
	%RLStatus.text = message
	%StartRL.disabled = not message.is_empty()


func _start_rl_match() -> void:
	%RLHealth.apply()
	var controls := _rl_selected_controls()
	var teams := _rl_selected_teams()
	if not controls.has(LocalRoster.ControlMode.RL):
		_update_rl_role_choices()
		return
	GameSession.rl_health = int(%RLHealth.value)
	GameSession.rl_random_maze = %RLMap.selected == 1
	GameSession.rl_map_density = %RLDensity.selected
	GameSession.rl_team_damage = %RLTeamDamage.button_pressed
	GameSession.rl_time_scale = clampf(float(%RLSpeed.get_selected_id()), 1.0, GameSession.MAX_RL_TIME_SCALE)
	GameSession.rl_parallel_games = clampi(%RLParallelGames.get_selected_id(), 1, GameSession.MAX_RL_PARALLEL_GAMES)
	GameSession.rl_controls = controls.duplicate()
	GameSession.rl_teams = teams.duplicate()
	GameSession.start_local(
		GameSession.rl_health,
		1,
		GameSession.rl_random_maze,
		GameSession.rl_map_density,
		GameSession.rl_team_damage,
		controls,
		teams,
		true,
		GameSession.rl_time_scale,
		GameSession.rl_parallel_games,
	)


func _populate_role_type_options(role: OptionButton) -> void:
	role.clear()
	role.add_item("空位", LocalRoster.ControlMode.EMPTY)
	for mode in LocalRoster.BOT_MODES:
		role.add_item(LocalRoster.CONTROL_NAMES[mode], mode)
	role.add_item("玩家", LocalRoster.ControlMode.WASD)
	role.add_item("外部 AI", LocalRoster.ControlMode.EXTERNAL)


func _configure_role_type_options() -> void:
	for role in _role_types:
		var selected := role.get_selected_id()
		_populate_role_type_options(role)
		var selected_index := role.get_item_index(selected)
		role.select(maxi(0, selected_index))


func _role_type_changed(_selected_index: int, row: int) -> void:
	var role := _role_types[row].get_selected_id()
	if GameSession.in_lobby:
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		var mode := _role_controls[row].get_selected_id() if LocalRoster.is_human_mode(role) else role
		GameSession.set_lobby_role(slot, mode)
	else:
		_role_changed(role, row)


func _role_team_changed(alliance: int, row: int) -> void:
	var slot: int = LocalRoster.DISPLAY_ORDER[row]
	if GameSession.in_lobby and multiplayer.is_server() and GameSession.lobby_owners[slot] == 0:
		GameSession.set_unoccupied_lobby_team(slot, alliance)
	else:
		_role_changed(alliance, row)


func _set_role_card(row: int, mode: int, team: int) -> void:
	var slot: int = LocalRoster.DISPLAY_ORDER[row]
	var role := LocalRoster.ControlMode.WASD if LocalRoster.is_human_mode(mode) else mode
	var role_index := _role_types[row].get_item_index(role)
	_role_types[row].select(maxi(0, role_index))
	var player_mode := mode
	if not LocalRoster.is_human_mode(mode):
		player_mode = LocalRoster.ControlMode.WASD if GameSession.in_lobby else LocalRoster.PREFERRED_CONTROLS[slot]
	_role_controls[row].select(maxi(0, _role_controls[row].get_item_index(player_mode)))
	_role_teams[row].select(maxi(0, _role_teams[row].get_item_index(team)))


func _role_changed(_index: int, row: int) -> void:
	if GameSession.in_lobby:
		_choose_lobby_seat(row)
		return
	_local_role_draft = _selected_roles()
	_local_team_draft = _selected_teams()
	_update_role_choices()


func _choose_lobby_seat(row: int) -> void:
	var slot: int = LocalRoster.DISPLAY_ORDER[row]
	var mode := _role_controls[row].get_selected_id()
	if not LocalRoster.is_human_mode(mode):
		return
	GameSession.choose_lobby_seat(slot, _role_teams[row].get_selected_id(), mode)


func _show_lobby() -> void:
	var host := multiplayer.is_server()
	%RoleSetupTitle.text = "远程联机房间"
	_configure_role_type_options()
	%RoleBack.text = "离开房间"
	%LobbySettings.show()
	var counts := LocalRoster.team_sizes(GameSession.lobby_participants(), GameSession.match_teams)
	var team_sizes := PackedStringArray()
	for team in range(counts.size()):
		team_sizes.append("%s %d" % [LocalRoster.ALLIANCE_NAMES[team], counts[team]])
	%LobbyTeamSizes.text = "   ·   ".join(team_sizes)
	%LobbyTeamSizes.show()
	for row in range(_role_types.size()):
		var slot: int = LocalRoster.DISPLAY_ORDER[row]
		var mode := GameSession.match_controls[slot]
		var owner := GameSession.lobby_owners[slot]
		var mine := slot == GameSession.local_slot
		var seat := _role_seats[row]
		_set_role_card(row, mode, GameSession.match_teams[slot])
		_role_types[row].visible = host
		_role_types[row].disabled = owner != 0
		seat.show()
		seat.disabled = not LocalRoster.is_human_mode(mode) or owner != 0
		if owner != 0:
			seat.text = GameSession.match_nicknames[slot] + ("（你）" if mine else "")
		elif LocalRoster.is_human_mode(mode):
			seat.text = "选择这辆车"
		else:
			seat.text = LocalRoster.CONTROL_NAMES[mode]
		seat.tooltip_text = seat.text
		_role_teams[row].disabled = not (mine or (host and owner == 0))
		_role_teams[row].visible = mode != LocalRoster.ControlMode.EMPTY
		_role_controls[row].disabled = not mine
		_role_controls[row].visible = LocalRoster.is_human_mode(mode)
		_role_controls[row].tooltip_text = LocalRoster.CONTROL_GUIDES[mode]
	%StartRoles.visible = host
	%StartRoles.text = "开始对战"
	var message := GameSession.lobby_start_error() if host else "等待房主开始对战。"
	%RoleStatus.text = message
	%StartRoles.disabled = not message.is_empty()
	if _showing_room_rules:
		if not host:
			_load_room_rules()
		return
	if not role_setup.visible:
		_show_panel(role_setup, %RoleBack)
	elif get_viewport().gui_get_focus_owner() == null:
		%RoleBack.grab_focus()


func _selected_roles() -> PackedInt32Array:
	var controls := PackedInt32Array([0, 0, 0, 0])
	for row in range(_role_types.size()):
		var team: int = LocalRoster.DISPLAY_ORDER[row]
		var role := _role_types[row].get_selected_id()
		controls[team] = _role_controls[row].get_selected_id() if LocalRoster.is_human_mode(role) else role
	return controls


func _selected_teams() -> PackedInt32Array:
	var teams := PackedInt32Array([0, 1, 2, 3])
	for row in range(_role_teams.size()):
		var team: int = LocalRoster.DISPLAY_ORDER[row]
		teams[team] = _role_teams[row].get_selected_id()
	return teams


func _update_role_choices() -> void:
	for team in range(_role_types.size()):
		var role := _role_types[team].get_selected_id()
		var controls := _role_controls[team]
		controls.visible = LocalRoster.is_human_mode(role)
		controls.disabled = not LocalRoster.is_human_mode(role)
		controls.tooltip_text = LocalRoster.CONTROL_GUIDES[controls.get_selected_id()]
		_role_teams[team].show()
		_role_teams[team].disabled = role == LocalRoster.ControlMode.EMPTY
	var message := LocalRoster.team_selection_error(_selected_roles(), _selected_teams())
	%RoleStatus.text = message
	%StartRoles.disabled = not message.is_empty()


func _start_selected_match() -> void:
	if GameSession.in_lobby:
		GameSession.start_online_match()
		return
	var controls := _selected_roles()
	var teams := _selected_teams()
	GameSession.start_configured(_local_rules, controls, teams)


func _update_protection_limit(seconds: float) -> void:
	var limit := 3 if seconds == 0.0 else mini(3, int(seconds) - 1)
	rule_grid.get_node("protection").max_value = limit


func _update_density_option(map_index: int) -> void:
	var editable: bool = map_index > 0 and map_index < 3 and not rule_grid.get_node("random_maze").disabled
	rule_grid.get_node("map_density").disabled = not editable
	var seed_field := rule_grid.get_node("map_seed") as SpinBox
	seed_field.editable = editable
	if editable and seed_field.value == 0:
		_shuffle_map()
	seed_field.min_value = 1 if editable else 0
	%ShuffleMap.disabled = not editable
	%MapHint.text = (
		"纯空地\n仅保留四周边界墙" if map_index == 3
		else ("首局预览\n后续每局种子加 1" if map_index > 0 else "经典地图\n固定布局")
	)
	%MapPreview.queue_redraw()


func _shuffle_map() -> void:
	rule_grid.get_node("map_seed").value = randi_range(1, 2147483647)


func _draw_preview() -> void:
	var maze := Maze.new()
	var mode: int = rule_grid.get_node("random_maze").selected
	if mode == 3:
		maze.wall_points = PackedVector2Array()
	elif mode > 0:
		maze.randomize_layout(int(rule_grid.get_node("map_seed").value),
			rule_grid.get_node("map_density").selected, true, mode == 2)
	var preview: Control = %MapPreview
	var ratio := preview.size / maze.size
	var points := maze.all_wall_points()
	preview.draw_rect(Rect2(Vector2.ZERO, preview.size), Maze.FLOOR_COLOR)
	for index in range(0, points.size(), 2):
		preview.draw_line(points[index] * ratio, points[index + 1] * ratio, Maze.WALL_COLOR, 2.0)
	maze.free()


func _show_join_setup() -> void:
	GameSession.close_room()
	_show_rooms([])
	_show_panel(join_setup, room_list)
	if _room_search.search_rooms(GameSession.discovery_interface) != OK:
		%DiscoveryStatus.text = "无法启动局域网搜索。请确认 UDP 27043 未被占用，也可以手动输入地址。"


func _show_rooms(addresses: Array[String]) -> void:
	var selected := room_list.get_selected_items()
	var previous := room_list.get_item_text(selected[0]) if not selected.is_empty() else ""
	room_list.clear()
	for room_address in addresses:
		var index := room_list.add_item(room_address)
		if room_address == previous:
			room_list.select(index)
	if not addresses.is_empty() and room_list.get_selected_items().is_empty():
		room_list.select(0)
	%DiscoveryStatus.text = "正在通过广播与组播搜索局域网房间…" if addresses.is_empty() else "找到 %d 个可加入的房间" % addresses.size()
	_update_join_buttons()


func _join_selected_room() -> void:
	var selected := room_list.get_selected_items()
	if not selected.is_empty() and not GameSession.is_online():
		GameSession.join(room_list.get_item_text(selected[0]), GameSession.local_nickname)


func _join_manual() -> void:
	if not GameSession.is_online():
		GameSession.join(address.text.strip_edges(), GameSession.local_nickname)


func _update_join_buttons() -> void:
	var busy := GameSession.is_online()
	%JoinSelected.disabled = busy or room_list.get_selected_items().is_empty()
	%JoinManual.disabled = busy


func _update_status(message: String) -> void:
	status_label.text = message
	%JoinStatus.text = message
	_update_join_buttons()


func _load_settings() -> void:
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
	GameSession.discovery_interface = str(config.get_value("network", "interface", ""))
	_refresh_interfaces()
	var saved_nickname := str(config.get_value("profile", "nickname", "玩家")).strip_edges().substr(0, 12)
	GameSession.local_nickname = saved_nickname if not saved_nickname.is_empty() else "玩家"
	nickname.text = GameSession.local_nickname
	fullscreen.button_pressed = config.get_value("display", "fullscreen", false)
	vsync.button_pressed = config.get_value("display", "vsync", true)
	var saved_size: Variant = config.get_value("display", "resolution", DEFAULT_RESOLUTION)
	_load_resolution_options(saved_size if saved_size is Vector2i else DEFAULT_RESOLUTION)
	_confirmed_resolution_index = resolution.selected
	_apply_settings()


func _refresh_interfaces() -> void:
	lan_interface.clear()
	lan_interface.add_item("自动选择")
	lan_interface.set_item_metadata(0, "")
	lan_interface.select(0)
	for device in LanDiscovery.interfaces():
		lan_interface.add_item("%s · %s" % [device.label, device.ip])
		var index := lan_interface.item_count - 1
		lan_interface.set_item_metadata(index, device.id)
		if device.id == GameSession.discovery_interface:
			lan_interface.select(index)
	lan_interface.disabled = OS.has_feature("web")


func _load_resolution_options(preferred: Vector2i) -> void:
	var limit: Vector2i = WINDOW_RESOLUTIONS.back()
	if DisplayServer.get_name() != "headless" and not OS.has_feature("web"):
		var window := get_window()
		var frame := window.get_size_with_decorations() - window.size
		limit = DisplayServer.screen_get_usable_rect(window.current_screen).size - frame

	var sizes: Array[Vector2i] = []
	for size: Vector2i in WINDOW_RESOLUTIONS:
		if size.x <= limit.x and size.y <= limit.y:
			sizes.append(size)
	if sizes.is_empty():
		var scale_factor := minf(float(limit.x) / DEFAULT_RESOLUTION.x, float(limit.y) / DEFAULT_RESOLUTION.y)
		sizes.append(Vector2i(Vector2(DEFAULT_RESOLUTION) * scale_factor))

	for size in sizes:
		resolution.add_item("%d × %d" % [size.x, size.y])
		resolution.set_item_metadata(resolution.item_count - 1, size)

	var selected := sizes.find(preferred)
	if selected == -1:
		selected = sizes.find(DEFAULT_RESOLUTION)
	resolution.select(maxi(selected, 0))


func _save_settings() -> void:
	GameSession.local_nickname = nickname.text.strip_edges().substr(0, 12)
	if GameSession.local_nickname.is_empty():
		GameSession.local_nickname = "玩家"
	nickname.text = GameSession.local_nickname
	_apply_settings()
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
	GameSession.discovery_interface = lan_interface.get_selected_metadata()
	config.set_value("network", "interface", GameSession.discovery_interface)
	config.set_value("profile", "nickname", GameSession.local_nickname)
	config.set_value("display", "fullscreen", fullscreen.button_pressed)
	config.set_value("display", "resolution", resolution.get_item_metadata(_confirmed_resolution_index))
	config.set_value("display", "vsync", vsync.button_pressed)
	var error := config.save(SETTINGS_PATH)
	settings_status.text = "设置已保存。" if error == OK else "当前设置已应用，但无法保存。"


func _preview_resolution(index: int) -> void:
	if resolution.disabled or index == _confirmed_resolution_index:
		return
	_previous_window_size = get_window().size
	_apply_settings()
	_resolution_deadline = Time.get_ticks_msec() + RESOLUTION_CONFIRM_SECONDS * 1000
	_process(0.0)
	settings.process_mode = Node.PROCESS_MODE_DISABLED
	resolution_dialog.show()
	%RestoreResolution.grab_focus()
	set_process(true)


func _process(_delta: float) -> void:
	var remaining_ms := _resolution_deadline - Time.get_ticks_msec()
	if remaining_ms <= 0:
		_revert_resolution()
		return
	var seconds := ceili(remaining_ms / 1000.0)
	var size: Vector2i = resolution.get_selected_metadata()
	%ResolutionCountdown.text = "%d × %d\n%d 秒后恢复原分辨率。" % [size.x, size.y, seconds]


func _confirm_resolution() -> void:
	if Time.get_ticks_msec() >= _resolution_deadline:
		_revert_resolution()
		return
	_confirmed_resolution_index = resolution.selected
	_close_resolution_dialog()
	_save_settings()


func _revert_resolution() -> void:
	resolution.select(_confirmed_resolution_index)
	get_window().size = _previous_window_size
	_close_resolution_dialog()
	settings_status.text = "已恢复原分辨率。"


func _close_resolution_dialog() -> void:
	set_process(false)
	resolution_dialog.hide()
	settings.process_mode = Node.PROCESS_MODE_INHERIT
	resolution.grab_focus()


func _fit_resolution_overlay() -> void:
	var viewport_size := get_viewport_rect().size
	resolution_dialog.position = (size - viewport_size) * 0.5
	resolution_dialog.size = viewport_size


func _is_embedded_window() -> bool:
	var window := get_window()
	if window.is_embedded() or DisplayServer.get_name() == "embedded":
		return true
	# On Windows the editor parents the game's native window and removes its frame and maximize control.
	return OS.has_feature("windows") and window.mode == Window.MODE_WINDOWED \
		and window.borderless and not window.is_maximize_allowed()


func _apply_settings() -> void:
	fullscreen.disabled = _embedded_window
	resolution.disabled = _embedded_window or fullscreen.button_pressed or OS.has_feature("web")
	if _embedded_window:
		resolution.tooltip_text = "嵌入窗口的大小由编辑器调整。"
	if DisplayServer.get_name() == "headless":
		return
	var mode := DisplayServer.WINDOW_MODE_FULLSCREEN if fullscreen.button_pressed else DisplayServer.WINDOW_MODE_WINDOWED
	if not _embedded_window and DisplayServer.window_get_mode() != mode:
		DisplayServer.window_set_mode(mode)
	if not resolution.disabled:
		var window := get_window()
		var size: Vector2i = resolution.get_selected_metadata()
		if window.size != size:
			window.size = size
	var sync_mode := DisplayServer.VSYNC_ENABLED if vsync.button_pressed else DisplayServer.VSYNC_DISABLED
	DisplayServer.window_set_vsync_mode(sync_mode)
