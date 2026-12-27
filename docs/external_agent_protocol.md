# 外部 AI · 用画面控制坦克

[← 项目首页](../README.md) · [最小示例](#最小示例) · [控制命令](#控制命令) · [观测消息](#观测消息) · [错误消息](#错误消息)

想让 OpenCV 找出墙角的红车，再试着打出一发反弹弹？游戏会给你**迷宫画面、静态地图和自己的状态**。敌人的位置和速度需要从画面中估计。需要全部坦克和弹丸的真实状态时，请使用[本地训练接口](rl_training_protocol.md)。

| 连接 | 观测 | 发送控制 | 失联停车 |
| --- | --- | --- | --- |
| `ws://127.0.0.1:27044` | 状态 15 Hz，默认画面 5 Hz | 建议 30 Hz，上限 60 Hz | 500 ms |

## 启用步骤

1. 在本地游戏或远程联机房间中，将至少一个角色的类型设为「外部 AI」。
2. 开始对局。默认监听地址为 `ws://127.0.0.1:27044`。
3. 运行 Agent，先发送 `hello`，再认领一个可用席位。

**席位按车色编号**，绿车 `0`、红车 `1`、黄车 `2`、蓝车 `3`。组队后同一队可以有多辆车，请按 `available_slots` 选车。远程联机时由房主运行服务，Agent 默认连接房主本机。

## 最小示例

在运行游戏的电脑上执行 `python -m pip install "websockets>=12"`。开始对局后运行下面的 Python 代码。它会认领第一辆可用的车，读取一次自身状态，发送停车指令，然后断开并释放席位。

```python
import json

from websockets.sync.client import connect


def receive(ws, expected):
    while True:
        message = json.loads(ws.recv(timeout=5))
        if message["type"] in ("error", "match_end"):
            raise RuntimeError(message)
        if message["type"] == expected:
            return message


with connect("ws://127.0.0.1:27044", max_size=8 * 1024 * 1024) as ws:
    ws.send(json.dumps({"type": "hello", "protocol": 1}))
    slots = receive(ws, "hello_ack")["available_slots"]
    if not slots:
        raise RuntimeError("请在房间中设置一个空闲的外部 AI 席位")
    ws.send(json.dumps({"type": "claim", "slot": slots[0]}))
    claim = receive(ws, "claim_ack")
    print(receive(ws, "observation")["self"])
    ws.send(json.dumps({
        "type": "control", "match_id": claim["match_id"], "seq": 1,
        "throttle": 0.0, "steering": 0.0, "fire": False,
    }))
```

持续控制时，保持连接，循环读取 `observation` 并递增 `seq`。只在收到 `frame` 时解码图片，这样两帧画面之间也能按最新车身状态调整方向。

## 网络配置

默认只监听回环地址。需要改变监听地址或端口时，在启动 Godot 或游戏可执行文件前设置环境变量：

```powershell
$env:TANK_AGENT_BIND = "127.0.0.1"
$env:TANK_AGENT_PORT = "27044"
```

`TANK_AGENT_BIND` 也可以设为 `::1`。只有确实需要其他机器连接时才应改为局域网或公网地址，并自行配置防火墙。

## 协议版本

当前协议版本为 `1`。所有消息都是 UTF-8 JSON 文本，单条客户端消息上限为 16 KiB。

### 建立连接

客户端发送：

```json
{"type":"hello","protocol":1}
```

服务端返回：

```json
{
  "type":"hello_ack",
  "protocol":1,
  "available_slots":[0,2],
  "observation_hz":15.0,
  "control_rate_hz":60,
  "control_timeout_ms":500
}
```

对局切换或外部席位变化时，服务端会推送：

```json
{"type":"available_slots_changed","available_slots":[0],"match_id":"..."}
```

### 认领席位

每条连接只能认领一个外部 AI 席位：

```json
{"type":"claim","slot":0}
```

成功返回：

```json
{
  "type":"claim_ack",
  "slot":0,
  "team":0,
  "match_id":"...",
  "map":{
    "coordinate_space":"arena_pixels_y_down",
    "angle_unit":"radians",
    "origin":[30,24],
    "width":900,
    "height":600,
    "wall_width":6,
    "walls":[[30,24,930,24]],
    "vehicle":{
      "collision_shape":"rectangle",
      "collision_size":[30,24],
      "max_speed":155.0,
      "max_turn_speed":3.0,
      "fire_cooldown":0.35,
      "muzzle_offset":[26,0]
    },
    "projectile":{
      "collision_radius":3.0,
      "speed":420.0,
      "lifetime":3.0,
      "max_bounces":2,
      "damage":1
    }
  },
  "control":{
    "throttle_range":[-1,1],
    "steering_range":[-1,1],
    "fire":"per_request"
  }
}
```

`walls` 的每一项是墙体中心线 `[start_x, start_y, end_x, end_y]`。坐标与坦克的 `position` 位于同一 Arena 坐标系，单位为像素，`+y` 向下。`origin` 是左边界与上边界中心线的交点，宽高为相对边界中心线间距。实际碰撞矩形从墙段包围盒向四周扩展 `wall_width / 2`。`vehicle` 给出碰撞矩形、最大速度、最大转向速度、开火冷却和炮口偏移，`projectile` 给出弹丸碰撞半径、速度、寿命、最大反弹次数和伤害。速度单位均为像素/秒，角度单位为弧度。

### 控制命令

建议以 30 Hz 发送控制：

```json
{
  "type":"control",
  "seq":12,
  "match_id":"...",
  "throttle":1.0,
  "steering":-0.25,
  "fire":true
}
```

| 字段 | 范围 | 含义 |
| --- | --- | --- |
| `throttle` | `[-1, 1]` | `1` 前进，`-1` 后退，`0` 停止 |
| `steering` | `[-1, 1]` | 底盘转向角速度比例 |
| `fire` | 布尔值 | `true` 请求开火。同一物理步内多次请求合并为一次，后续 `false` 保留待处理请求，处理后自动清除 |
| `seq` | 严格递增整数 | 防止重复或乱序控制 |
| `match_id` | 字符串 | 可选。出现时必须与当前对局一致 |

服务端最多接受 60 条控制消息/秒。控制值会限幅。超过 500 ms 未收到新控制时，油门和转向自动归零，待处理的开火请求过期。断开连接、本地暂停或本局结束时也会停车。远程联机中，主机打开指南或退出确认时外部 AI 继续运行。

### 观测设置

默认以 5 Hz 附带画面，可以按 Agent 的处理能力调整：

```json
{"type":"set_observation","include_frame":true,"frame_hz":3}
```

`frame_hz` 最大为 10。纯规划或状态估计算法可关闭画面：

```json
{"type":"set_observation","include_frame":false}
```

## 观测消息

服务端约 15 Hz 返回：

```json
{
  "type":"observation",
  "seq":42,
  "match_id":"...",
  "server_time":123.456,
  "physics_tick":7200,
  "phase":"running",
  "include_frame":true,
  "game":{"round":1,"rounds":3,"team_damage":true},
  "self":{
    "slot":0,
    "team":0,
    "position":[312.5,248.0],
    "rotation":0.75,
    "velocity":[42.0,0.0],
    "health":3,
    "max_health":3,
    "alive":true,
    "fire_cooldown":0.12,
    "ammo_remaining":-1,
    "can_fire":false,
    "control":{"throttle":1.0,"steering":-0.25}
  },
  "frame":{
    "format":"png_base64",
    "width":900,
    "height":600,
    "data":"iVBORw0KGgo...",
    "world_rect":{"x":30,"y":24,"width":900,"height":600},
    "coordinate_space":"arena_pixels_y_down"
  }
}
```

`phase` 为 `running`、`waiting_for_players`、`paused` 或 `round_finished`。观测不会提供敌方坦克的坐标、速度、血量、控制命令或 AI 内部状态。Agent 若需要敌方目标信息，必须从 PNG 画面自行检测和估计。

**能否开火**看 `self.can_fire`。`ammo_remaining` 为 `-1` 表示不限弹药，`0` 表示已打光。冷却结束时还要考虑存活状态和对局阶段。

### 把检测框中心换成地图坐标

`frame.data` 是 Base64 编码的 PNG。窗口裁剪或缩放后，用该帧的 `world_rect` 换算检测点 `(u, v)`，原点在左上角，向右和向下为正。

```text
x = world_rect.x + u × world_rect.width  / frame.width
y = world_rect.y + v × world_rect.height / frame.height
```

画面来自游戏窗口，可能包含覆盖在地图上的界面。图像可以复用缓存，`physics_tick` 标记的是状态采样时刻。无界面运行时应允许观测缺少 `frame`。

## 错误消息

```json
{"type":"error","code":"slot_unavailable","message":"该席位不存在、不是外部 AI，或已被认领。"}
```

| 错误码 | 处理方式 |
| --- | --- |
| `protocol_mismatch` | 升级 Agent 后重新连接 |
| `hello_required` | 先发送 `hello` |
| `match_not_ready` | 等待对局开始或 `available_slots_changed` |
| `slot_unavailable` | 重新选择 `available_slots` 中的席位 |
| `already_claimed` | 当前连接已经控制一辆车 |
| `invalid_claim` | 用整数填写 `slot` |
| `invalid_observation` | 检查 `include_frame` 和 `frame_hz` 的类型 |
| `claim_required` | 先认领席位 |
| `sequence_rejected` | 使用更大的 `seq` |
| `control_rate_limited` | 降低控制发送频率 |
| `invalid_control` | 发送有限数值 |
| `match_mismatch` | 旧对局已结束，等待新对局并重新认领 |

## 连接生命周期

- 对局切换时，服务端发送 `match_end`，清除旧席位绑定。Agent 可以继续使用当前 WebSocket，等待新的 `available_slots_changed` 后重新 `claim`。
- 连接关闭时，该席位立即失去控制权，坦克停车。
- 同一席位同一时刻只允许一个连接控制。
- 对局客户端不能发送外部 Agent 控制命令，只有权威端接受并执行。

[查看 WebSocket 服务端](../game/network/external_agent_server.gd) · [查看观测字段生成逻辑](../game/arena/arena_observations.gd)
