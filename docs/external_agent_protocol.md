# 外部 AI WebSocket 协议

《坦克动动荡》通过本机 WebSocket 服务向独立 Agent 提供游戏画面、静态地图和己方状态。Agent 通过同一连接提交底盘油门、转向和开火请求。服务端仍然是唯一的权威模拟端。

## 启用步骤

1. 在本地游戏或远程联机房间中，将至少一个角色的类型设为「外部 AI」。
2. 开始对局。默认监听地址为 `ws://127.0.0.1:27044`。
3. 运行 Agent，先发送 `hello`，再认领一个可用席位。
4. 服务端每 15 Hz 发送一次观测，默认每 5 Hz 附带一张 PNG 游戏画面。

远程联机时，只有房主可以托管外部 Agent。加入者本地不会开放可控制的席位。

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

默认每 5 Hz 附带画面，可以按 Agent 的处理能力调整：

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

PNG 是游戏画面裁剪到迷宫区域后的图像。通常只包含地板、墙体、坦克和弹丸，不包含底部比分栏。若窗口尺寸较小导致画面被裁切，`frame.world_rect` 会给出该图像实际覆盖的 Arena 坐标范围。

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

## 参考客户端

`tools/external_agent/example_client.py` 提供一个最小闭环示例：

```powershell
python -m pip install websockets
python tools/external_agent/example_client.py --slot 0 --frame-file agent_frame.png
```

示例会让坦克周期转向、前进并开火，把收到的第一帧保存为 PNG。实际算法可以替换其中的决策函数。
