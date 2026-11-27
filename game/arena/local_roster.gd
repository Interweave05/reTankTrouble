extends RefCounted

enum ControlMode { EMPTY, AI, WASD, ARROWS, MOUSE, IJKL }

# Green and red occupy the first two slots used by LAN matches.
const TEAM_NAMES := ["绿方", "红方", "黄方", "蓝方"]
const DISPLAY_ORDER := [1, 2, 3, 0]
const HULL_COLORS := [Color("#438348"), Color("#ab3d33"), Color("#d6a52d"), Color("#3984bd")]
const TEXT_COLORS := [Color("#3b6e3b"), Color("#9c3629"), Color("#805500"), Color("#205e8d")]
const DEFAULT_CONTROLS := [ControlMode.WASD, ControlMode.AI, ControlMode.EMPTY, ControlMode.EMPTY]
const PREFERRED_CONTROLS := [ControlMode.WASD, ControlMode.ARROWS, ControlMode.MOUSE, ControlMode.IJKL]
const PLAYER_MODES := [ControlMode.WASD, ControlMode.ARROWS, ControlMode.MOUSE, ControlMode.IJKL]
const CONTROL_NAMES := ["空位", "AI", "WASD + 空格", "方向键 + 回车", "鼠标", "IJKL + O"]
const CONTROL_GUIDES := [
	"", "电脑控制", "W/S 前进和后退，A/D 转向，空格开火。",
	"↑/↓ 前进和后退，←/→ 转向，回车开火。",
	"朝鼠标转向，按住右键前进，左键开火。",
	"I/K 前进和后退，J/L 转向，O 开火。",
]
const KEY_BINDINGS := {
	ControlMode.WASD: [KEY_W, KEY_S, KEY_A, KEY_D, KEY_SPACE],
	ControlMode.ARROWS: [KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_ENTER],
	ControlMode.IJKL: [KEY_I, KEY_K, KEY_J, KEY_L, KEY_O],
}


static func selection_error(controls: PackedInt32Array) -> String:
	if controls.size() != TEAM_NAMES.size():
		return "请选择四个席位的类型。"
	var players := 0
	var used_controls: Array[int] = []
	for mode in controls:
		if mode == ControlMode.EMPTY:
			continue
		if mode < ControlMode.AI or mode >= CONTROL_NAMES.size():
			return "请选择有效的操作方式。"
		players += 1
		if mode == ControlMode.AI:
			continue
		if used_controls.has(mode):
			return "玩家的操作方式重复，请为每位玩家选择不同操作。"
		used_controls.append(mode)
	return "至少需要两个参赛角色。" if players < 2 else ""
