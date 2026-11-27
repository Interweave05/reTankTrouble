extends Control

const SETTINGS_PATH := "user://settings.cfg"
const RESOLUTION_CONFIRM_SECONDS := 10
const DEFAULT_RESOLUTION := Vector2i(960, 755)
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
@onready var role_setup: VBoxContainer = %RoleSetup
@onready var match_health: SpinBox = %MatchHealth
@onready var match_rounds: SpinBox = %MatchRounds
@onready var match_map: OptionButton = %MatchMap
@onready var match_density: OptionButton = %MatchDensity
@onready var match_self_damage: CheckButton = %MatchSelfDamage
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
@onready var settings_status: Label = %SettingsStatus

var _hosting := false
var _role_types: Array[OptionButton] = []
var _role_controls: Array[OptionButton] = []
var _room_search := LanDiscovery.new()
var _confirmed_resolution_index := 0
var _previous_window_size := Vector2i.ZERO
var _resolution_deadline := 0
var _embedded_window := false


func _ready() -> void:
	get_window().title = $Title.text
	_embedded_window = _is_embedded_window()
	get_viewport().size_changed.connect(_fit_resolution_overlay)
	_fit_resolution_overlay()
	GameSession.status_changed.connect(_update_status)
	add_child(_room_search)
	_room_search.rooms_changed.connect(_show_rooms)
	match_health.value = GameSession.match_health
	match_rounds.value = GameSession.match_rounds
	match_map.select(1 if GameSession.match_random_maze else 0)
	match_density.select(GameSession.match_map_density)
	match_self_damage.button_pressed = GameSession.match_self_damage
	_update_density_option(match_map.selected)
	match_map.item_selected.connect(_update_density_option)
	%Local.pressed.connect(func(): _show_setup(false))
	%StartLocal.pressed.connect(_start_match)
	%LocalBack.pressed.connect(_return_home)
	%RoleBack.pressed.connect(_return_home)
	%StartRoles.pressed.connect(_start_local_match)
	_build_role_choices()
	%Online.pressed.connect(func(): _show_panel(lan, %Host))
	%Options.pressed.connect(func(): _show_panel(settings, fullscreen))
	%Quit.pressed.connect(func(): get_tree().quit())
	%Host.pressed.connect(func(): _show_setup(true))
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
	set_process(false)
	%Online.disabled = OS.has_feature("web")
	%Quit.disabled = OS.has_feature("web")

	if GameSession.status.is_empty():
		_show_panel(home, %Local)
	else:
		_update_status(GameSession.status)
		_show_panel(lan, %Host)


func _draw() -> void:
	for wall: Vector4 in WALLS:
		draw_line(Vector2(wall.x, wall.y), Vector2(wall.z, wall.w), Color("#c9cbc2"), 4.0)
	draw_rect(Rect2(72, 80, 32, 22), Color("#438348"))
	draw_rect(Rect2(103, 88, 12, 5), Color("#438348"))
	draw_rect(Rect2(854, 602, 32, 22), Color("#ab3d33"))
	draw_rect(Rect2(843, 610, 12, 5), Color("#ab3d33"))


func _unhandled_key_input(event: InputEvent) -> void:
	if resolution_dialog.visible and event.is_action_pressed("ui_cancel"):
		_revert_resolution()
		return
	if event.is_action_pressed("ui_cancel") and not home.visible:
		if resolution_dialog.visible:
			_revert_resolution()
		else:
			_return_home()


func _show_panel(panel: Control, focus: Control) -> void:
	if join_setup.visible and panel != join_setup:
		_room_search.stop()
	home.visible = panel == home
	local_setup.visible = panel == local_setup
	role_setup.visible = panel == role_setup
	lan.visible = panel == lan
	join_setup.visible = panel == join_setup
	settings.visible = panel == settings
	focus.grab_focus()


func _return_home() -> void:
	if role_setup.visible:
		_show_panel(local_setup, %StartLocal)
		return
	if join_setup.visible:
		GameSession.close_room()
		_show_panel(lan, %Join)
		return
	if local_setup.visible and _hosting:
		_show_panel(lan, %Host)
		return
	if lan.visible:
		GameSession.close_room()
	_show_panel(home, %Local)


func _show_setup(hosting: bool) -> void:
	_hosting = hosting
	if hosting:
		GameSession.close_room()
	%SetupTitle.text = "局域网对局设置" if hosting else "本地对局设置"
	%StartLocal.text = "创建房间" if hosting else "下一步：选择角色"
	_show_panel(local_setup, %StartLocal)


func _start_match() -> void:
	match_health.apply()
	match_rounds.apply()
	if not _hosting:
		_show_panel(role_setup, _role_types[0])
		return
	if GameSession.host(
		int(match_health.value), int(match_rounds.value), match_map.selected == 1,
		match_density.selected, match_self_damage.button_pressed,
	) != OK:
		_show_panel(lan, %Host)


func _build_role_choices() -> void:
	for team in LocalRoster.DISPLAY_ORDER:
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 12)
		%RoleRows.add_child(row)

		var portrait := TankPortrait.new()
		portrait.hull_color = LocalRoster.HULL_COLORS[team]
		portrait.custom_minimum_size = Vector2(68, 34)
		portrait.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(portrait)
		var name_label := Label.new()
		name_label.text = LocalRoster.TEAM_NAMES[team]
		name_label.custom_minimum_size.x = 65.0
		name_label.add_theme_color_override("font_color", LocalRoster.TEXT_COLORS[team])
		row.add_child(name_label)

		var role := OptionButton.new()
		role.custom_minimum_size = Vector2(134, 44)
		role.add_item("空位")
		role.add_item("AI")
		role.add_item("玩家")
		row.add_child(role)
		_role_types.append(role)

		var controls := OptionButton.new()
		controls.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		for mode in LocalRoster.PLAYER_MODES:
			controls.add_item(LocalRoster.CONTROL_NAMES[mode], mode)
		row.add_child(controls)
		_role_controls.append(controls)

		var mode := GameSession.local_controls[team]
		role.select(mini(mode, 2))
		var player_mode: int = mode if mode >= 2 else LocalRoster.PREFERRED_CONTROLS[team]
		controls.select(controls.get_item_index(player_mode))
		role.item_selected.connect(_update_role_choices)
		controls.item_selected.connect(_update_role_choices)
	_update_role_choices()


func _selected_roles() -> PackedInt32Array:
	var controls := PackedInt32Array([0, 0, 0, 0])
	for row in range(_role_types.size()):
		var team: int = LocalRoster.DISPLAY_ORDER[row]
		var role := _role_types[row].selected
		controls[team] = _role_controls[row].get_selected_id() if role == 2 else role
	return controls


func _update_role_choices(_index: int = -1) -> void:
	for team in range(_role_types.size()):
		var controls := _role_controls[team]
		controls.disabled = _role_types[team].selected != 2
		controls.tooltip_text = LocalRoster.CONTROL_GUIDES[controls.get_selected_id()]
	var message := LocalRoster.selection_error(_selected_roles())
	%RoleStatus.text = message
	%StartRoles.disabled = not message.is_empty()


func _start_local_match() -> void:
	GameSession.start_local(
		int(match_health.value), int(match_rounds.value), match_map.selected == 1,
		match_density.selected, match_self_damage.button_pressed, _selected_roles(),
	)


func _update_density_option(map_index: int) -> void:
	match_density.disabled = map_index == 0


func _show_join_setup() -> void:
	GameSession.close_room()
	_show_rooms([])
	_show_panel(join_setup, room_list)
	if _room_search.search_rooms() != OK:
		%DiscoveryStatus.text = "无法启动搜索，可以输入主机 IP 加入。"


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
	%DiscoveryStatus.text = "正在搜索局域网房间…" if addresses.is_empty() else "找到 %d 个可加入的房间" % addresses.size()
	_update_join_buttons()


func _join_selected_room() -> void:
	var selected := room_list.get_selected_items()
	if not selected.is_empty() and not GameSession.is_online():
		GameSession.join(room_list.get_item_text(selected[0]))


func _join_manual() -> void:
	if not GameSession.is_online():
		GameSession.join(address.text.strip_edges())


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
	fullscreen.button_pressed = config.get_value("display", "fullscreen", false)
	vsync.button_pressed = config.get_value("display", "vsync", true)
	var saved_size: Variant = config.get_value("display", "resolution", DEFAULT_RESOLUTION)
	_load_resolution_options(saved_size if saved_size is Vector2i else DEFAULT_RESOLUTION)
	_confirmed_resolution_index = resolution.selected
	_apply_settings()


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
	_apply_settings()
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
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
