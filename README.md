# reTankTrouble

> 基于 Godot 的二维自主坦克对战与机器人算法实验平台 · 设计草案

## 项目目标

reTankTrouble 是一款受《坦克动荡》启发的二维俯视对战游戏。玩家在独立进程中编写 C++ Agent，根据游戏画面、静态地图和己方状态进行感知、规划和控制。浏览器用于进入对局、观战和查看调试信息。首个原型实现单房间 1 对 1，由外部 Agent 对战内置 AI。

场地采用浅灰底、细深灰墙和宽走廊，用红绿区分坦克。首张地图使用原创布局，调试图层默认关闭，生命值和用时放在场地下方。

## 架构与部署

使用 **Godot 4 标准版、GDScript 和 Compatibility 渲染器**。客户端和服务端放在同一个 Godot 项目中，共享场地与坦克场景，分别以 Web 客户端和原生服务端模式启动。C++ SDK 单独构建，作为外部 Agent 的接入库。

```mermaid
flowchart LR
    Host["HTTPS 静态托管"] -->|"加载 Godot Web 导出文件"| Web["浏览器 · Godot 客户端"]
    Web <-->|"WSS · 对局管理、观战与调试"| Server["原生 Godot · 对局服务端"]
    Agent["独立 C++ Agent"] <-->|"WebSocket · 观测与控制"| Server
    Server --> Physics["二维场景、物理与内置 AI"]
    Server --> Capture["SubViewport · 干净观测帧"]
    Server --> Records["对局记录与统计"]
```

| 组件 | 职责 |
| --- | --- |
| Godot Web 客户端 | 创建或加入对局，显示服务端画面、比分和调试图层 |
| 原生 Godot 服务端 | 持有权威状态，管理对局、权限与 WebSocket 会话，推进物理和 AI，生成观测与记录 |
| C++ SDK | 连接服务端、解析观测、发送控制和调试数据。参考 Agent 可用 OpenCV 做目标检测 |

本地用 Godot 的 Web 导出预览测试客户端，原生 Godot 进程在回环地址监听 WebSocket。公开部署时，将 Web 导出的 HTML、WASM 和资源文件放到 HTTPS 静态托管上，将原生对局服务作为独立进程部署，并为浏览器提供 WSS 地址。同一个域名也可以用静态托管或反向代理提供页面和 WSS 入口。浏览器里的 Godot 实例作为 WebSocket 客户端。 [Godot Web 导出](https://docs.godotengine.org/en/stable/tutorials/export/exporting_for_web.html) · [Godot WebSocket](https://docs.godotengine.org/en/stable/tutorials/networking/websocket.html)

首版服务端保留渲染能力，用独立 `SubViewport` 生成观战与 Agent 共用的干净画面。采集时冻结对应 tick 的渲染快照与己方状态，在绘制完成后读取图像，避免帧与状态错位。观战界面单独叠加 HUD 和调试图元。无 GPU 或显示环境的部署可在后续评估 CPU 图像生成，再验证无头模式下的视觉观测。 [Godot Viewport](https://docs.godotengine.org/en/stable/classes/class_viewport.html) · [Godot 专用服务器导出](https://docs.godotengine.org/en/stable/tutorials/export/exporting_for_dedicated_servers.html)

## 目标目录

在 Godot 项目管理器导入 `game/project.godot` 后按 **F5** 打开主菜单。

- **本地游戏**支持同一键盘双人。开局前可设置双方血量（1–10）、总局数（1–15），以及经典地图或每局随机迷宫。绿方用 **W/S** 前进或后退，**A/D** 转向，**空格**开火。红方用方向键移动和转向，**回车**开火。
- **局域网联机**支持两台桌面设备。主机点 **创建房间** 后设置血量、局数和地图，确认后进入地图等待。另一台设备输入迷宫边框上方显示的主机 IP 加入，使用 UDP `27042`。主机控制绿方，加入者控制红方，双方都用 **WASD + 空格**。
- **设置**可切换全屏和垂直同步，设置保存在本机。
- **退出游戏**关闭桌面程序。对局中点击右上角 **?** 或按 **F1** 打开中文操作指南。按 **Esc** 关闭指南或返回主菜单。

本地和局域网对局设置都可以开启「弹丸友伤」。该选项默认关闭，开启后反弹弹丸可以打伤开火者。随机迷宫可选稀疏、标准或密集三档，密度越高，内部墙段越多。经典地图使用固定布局。

普通弹丸最多反弹两次，命中坦克或超过存活时间后消失。

普通弹丸每次命中扣 1 点。生命值降到 0 时弹出结算框，同一步双方归零判平。每局胜者得 1 分，打完设定局数后按比分判胜。本地对战在 3 秒后自动进入下一局，也可按 **R** 或点击按钮立即继续。局域网对战需要双方各自按 **R** 或点击按钮确认。整场结束后，可在结算框沿用当前设置重赛，联机重赛也需要双方确认。

```text
reTankTrouble/
├── README.md
├── game/
│   ├── project.godot
│   ├── export_presets.cfg       # Web 客户端与原生服务端构建配置
│   ├── arena/                  # 对局场景、地图数据、墙体与碰撞生成
│   ├── tank/                   # 可复用坦克场景和底盘控制
│   ├── server/                 # 对局生命周期、内置 AI、会话、观测与记录
│   └── client/                 # 观战场景、HUD 与调试图层
├── sdk/
│   └── cpp/                    # CMake 库、公开头文件和协议实现
├── examples/
│   └── vision_agent/           # 通过 SDK 连接的参考 Agent
└── docs/
    └── protocol.md             # WebSocket 消息、坐标与版本约定
```

第一阶段只需创建 `game/project.godot`、`arena/` 和 `tank/`。联网、导出和 SDK 目录随对应阶段建立。将 Godot 生成的 `game/.godot/` 缓存加入 Git 忽略规则。 [Godot 版本控制](https://docs.godotengine.org/en/stable/tutorials/best_practices/version_control_systems.html)

## 地图、物理与内置 AI

- 地图存储墙段端点、墙宽和出生点。同一份数据生成可见的细墙和 `StaticBody2D` 碰撞体。以后可以加入受 RMUL 2027 场地启发的固定地图，以及可按种子生成的随机迷宫。随机地图用坦克的碰撞尺寸校验出生区、连通性和走廊净宽。 [Godot 2D 物理](https://docs.godotengine.org/en/stable/tutorials/physics/physics_introduction.html) · [RoboMaster 场地资料](https://bbs.robomaster.com/article/1970956)
- 坦克使用 `CharacterBody2D`。服务端在物理 tick 应用线速度、底盘角速度和炮塔角速度，并按规则处理碰撞、开火冷却、游戏弹丸、命中和胜负。初始建议为 60 Hz 物理、15 Hz 图像观测，联调后根据耗时调整。
- 内置 AI 使用有限状态机，从可达区域选点，经 A* 规划后沿路线巡逻。到达、超时或卡住时重新选点或规划。内置 AI 与外部 Agent 最终都通过同一底盘控制接口提交命令。

## 对外 C++ SDK

首版建议使用 C++20 和 CMake，将连接管理、协议解码、类型定义与算法示例分开。浏览器使用观战会话，Agent 使用带控制权限的会话。服务端验证对局标识和角色，限制每条连接的帧积压，慢连接可以跳过旧观测。控制写入下一次可用的物理 tick，超时或断连时将速度目标归零并取消开火请求。

| 消息 | 方向 | 数据 |
| --- | --- | --- |
| `match_info` | 服务端 → 客户端或 Agent | 协议版本、对局 ID、静态地图、坐标变换、图像尺寸和控制限幅 |
| `observation` | 服务端 → Agent | 对局 ID、tick、模拟时间、干净图像及己方位置、朝向、速度和炮塔状态 |
| `frame` | 服务端 → 观战端 | 对局 ID、tick、模拟时间、同源图像和公开比分 |
| `control` | Agent → 服务端 | 对局 ID、命令序号、观测 tick、线速度、底盘与炮塔角速度、开火请求 |
| `debug` | Agent → 服务端 → 观战端 | 对局 ID、tick、坐标系与图元，例如检测框、路径、轨迹和预测点 |
| `match_end` | 服务端 → 客户端或 Agent | 对局结果与对应角色可见的统计 |

建议控制和事件采用 JSON 文本消息，图像帧采用一条二进制消息，依次写入 **4 字节大端 JSON 长度、UTF-8 元数据、PNG 字节**。定稿时记录消息大小上限、错误码、重连规则、坐标单位和方向约定。Agent 从画面识别对手，对手坐标、速度和策略保留在服务端，观战接口和进行中的对局记录遵守同一观测边界。

## 调试与回放

调试图层可按需开启，按对局和 tick 对齐观战画面。标注通过独立消息传输，观测帧保持干净。每局记录地图数据、地图种子、规则版本、有效控制、状态快照、射击与碰撞事件、用时和结果。基础回放按保存的快照或帧播放，便于复查实际发生的对局。基于输入重跑的方式可用于受控实验，结果按指标或状态容差比较。 [Godot 发布与物理复现说明](https://docs.godotengine.org/en/stable/about/release_policy.html)

## 开发顺序与验收

| 阶段 | 交付 | 验收 |
| --- | --- | --- |
| M1 · 桌面原型 | Godot 固定细墙迷宫、两辆坦克、基础碰撞 | 编辑器按 F5 可运行，坦克能沿走廊移动和转向，顶墙会停下 |
| M2 · Agent 闭环 | 原生 Godot 对局服务、WebSocket、C++ SDK 和干净图像 | 独立 Agent 收到同一 tick 的画面和己方状态，发出控制后在后续帧看到坦克移动 |
| M3 · 浏览器观战 | Godot Web 导出、对局入口、比分和可折叠调试图层 | 浏览器能加入同一局，看到同源画面和对齐的标注，观战会话无驾驶权限 |
| M4 · 对战与实验 | 游戏弹丸规则、内置巡逻 AI、随机地图、统计和回放 | 能完成一局 1 对 1，抽查地图通过通行校验，记录可回看实际对局 |
