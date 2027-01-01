"""启动本地强化学习对局。"""

from __future__ import annotations

import argparse
import os
import socket
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

import yaml

if TYPE_CHECKING:
    from .windows_job import WindowsProcessJob


RL_ROOT = Path(__file__).resolve().parents[1]
REPO_ROOT = RL_ROOT.parent
DEFAULT_GAME_PATH = REPO_ROOT / "game"
SLOT_COUNT = 4


@dataclass
class GameLaunchConfig:
    executable: str | None = None
    game_path: str | None = None
    headless: bool = True
    port: int = 27045
    rl_slots: tuple[int, ...] = (0,)
    ai_slots: tuple[int, ...] = (1,)
    alliances: tuple[int, ...] = (0, 1, 0, 0)
    health: int = 3
    random_maze: bool = True
    map_density: int = 1
    team_damage: bool = True
    time_scale: float = 1.0
    parallel_games: int = 1
    log_dir: str = "logs/godot"

    @classmethod
    def from_mapping(cls, value: dict[str, Any] | None) -> "GameLaunchConfig":
        value = value or {}
        auto_launch = value.get("auto_launch")
        if isinstance(auto_launch, dict):
            # 房间布局属于可选的自动启动配置；正常训练直接读取游戏中的席位。
            value = {**value, **auto_launch}
        rl_slots = _slot_tuple(value.get("rl_slots", (0,)), fallback=(0,))
        ai_value = value.get("ai_slots", None)
        if ai_value is None:
            ai_slots = tuple(slot for slot in range(SLOT_COUNT) if slot not in rl_slots)
        else:
            ai_slots = _slot_tuple(ai_value, fallback=())
        alliances = _alliance_tuple(
            value.get("alliances"),
            rl_slots=rl_slots,
            ai_slots=ai_slots,
        )
        return cls(
            executable=_none_or_str(value.get("executable")),
            game_path=_none_or_str(value.get("game_path")),
            headless=bool(value.get("headless", True)),
            port=int(value.get("port", 27045)),
            rl_slots=rl_slots,
            ai_slots=ai_slots,
            alliances=alliances,
            health=int(value.get("health", 3)),
            random_maze=bool(value.get("random_maze", True)),
            map_density=int(value.get("map_density", 1)),
            team_damage=bool(value.get("team_damage", True)),
            time_scale=_time_scale(value.get("time_scale", 1.0)),
            parallel_games=min(16, max(1, int(value.get("parallel_games", 1)))),
            log_dir=str(value.get("log_dir", "logs/godot")),
        )


def find_godot_executable(explicit: str | None = None) -> Path:
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    env_value = os.environ.get("TANK_GODOT_EXE")
    if env_value:
        candidates.append(Path(env_value).expanduser())
    candidates.extend([
        REPO_ROOT / "Godot_v4.7.2" / "Godot_v4.7.2-stable_win64.exe",
        REPO_ROOT / "Godot_v4.7.2" / "Godot_v4.7.2-stable_win64_console.exe",
    ])
    candidates.extend(sorted(REPO_ROOT.glob("Godot_v*/*console.exe")))
    candidates.extend(sorted(REPO_ROOT.glob("Godot_v*/*.exe")))
    candidates.extend(sorted(REPO_ROOT.glob("Godot_v*")))
    for candidate in candidates:
        if candidate.is_file():
            if os.name == "nt" and candidate.name.casefold().endswith("_console.exe"):
                engine = candidate.with_name(candidate.name[:-len("_console.exe")] + ".exe")
                if engine.is_file():
                    return engine.resolve()
            return candidate.resolve()
    raise FileNotFoundError(
        "找不到 Godot 可执行文件。请设置 TANK_GODOT_EXE，"
        "或在 train_ppo.yaml 的 env.executable 中填写路径。"
    )


class GameLauncher:
    def __init__(self, config: GameLaunchConfig | dict[str, Any] | None = None) -> None:
        self.config = config if isinstance(config, GameLaunchConfig) else GameLaunchConfig.from_mapping(config)
        self.process: subprocess.Popen[bytes] | None = None
        self._job: WindowsProcessJob | None = None
        self._log_handle = None
        self._command: list[str] = []

    @property
    def command(self) -> list[str]:
        if self._command:
            return list(self._command)
        executable = find_godot_executable(self.config.executable)
        game_path = Path(self.config.game_path).expanduser() if self.config.game_path else DEFAULT_GAME_PATH
        if not game_path.is_absolute():
            game_path = (REPO_ROOT / game_path).resolve()
        command = [str(executable), "--path", str(game_path)]
        if self.config.headless:
            command.append("--headless")
        command.append("--")
        command.extend([
            "--rl-training",
            f"--rl-slots={_join_slots(self.config.rl_slots)}",
            f"--rl-ai-slots={_join_slots(self.config.ai_slots) if self.config.ai_slots else 'none'}",
            f"--rl-alliances={_join_slots(self.config.alliances)}",
            f"--rl-health={self.config.health}",
            f"--rl-random-maze={1 if self.config.random_maze else 0}",
            f"--rl-density={self.config.map_density}",
            f"--rl-team-damage={1 if self.config.team_damage else 0}",
            f"--rl-speed={self.config.time_scale:g}",
            f"--rl-parallel-games={self.config.parallel_games}",
        ])
        self._command = command
        return list(command)

    def start(self) -> subprocess.Popen[bytes]:
        if self.process is not None and self.process.poll() is None:
            return self.process
        self.stop()
        address = ("127.0.0.1", self.config.port)
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                if os.name == "nt":
                    probe.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
                else:
                    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(address)
                probe.listen(1)
        except OSError as error:
            raise RuntimeError(
                f"无法绑定训练端口 {address[0]}:{address[1]}，请检查端口是否已被占用或受到系统限制。"
            ) from error

        command = self.command
        log_dir = Path(self.config.log_dir).expanduser()
        if not log_dir.is_absolute():
            log_dir = REPO_ROOT / log_dir
        log_dir.mkdir(parents=True, exist_ok=True)
        log_path = log_dir / f"godot-rl-{self.config.port}-{time.strftime('%Y%m%d-%H%M%S')}.log"
        self._log_handle = log_path.open("w", encoding="utf-8")
        env = os.environ.copy()
        env["TANK_RL_PORT"] = str(self.config.port)
        try:
            self.process = subprocess.Popen(
                command,
                cwd=str(REPO_ROOT),
                env=env,
                stdout=self._log_handle,
                stderr=subprocess.STDOUT,
                text=False,
            )
            if os.name == "nt":
                from .windows_job import WindowsProcessJob

                self._job = WindowsProcessJob(self.process.pid)
        except BaseException:
            self.stop()
            raise
        return self.process

    def stop(self) -> None:
        process = self.process
        try:
            if self._job is not None:
                self._job.close()
                self._job = None
            elif process is not None and process.poll() is None:
                process.terminate()
            if process is not None:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
            self.process = None
        finally:
            if self._log_handle is not None:
                self._log_handle.close()
                self._log_handle = None

    def __enter__(self) -> "GameLauncher":
        self.start()
        return self

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        self.stop()


def load_launch_config(path: str | Path) -> GameLaunchConfig:
    config_path = Path(path).expanduser()
    if not config_path.is_absolute() and not config_path.is_file():
        config_path = RL_ROOT / config_path
    data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
    env_data = data.get("env", data)
    config = GameLaunchConfig.from_mapping(env_data)
    # 与训练和评估入口一致，YAML 内的相对路径以 rl 目录为基准。
    if config.game_path:
        config.game_path = str((RL_ROOT / Path(config.game_path).expanduser()).resolve())
    config.log_dir = str((RL_ROOT / Path(config.log_dir).expanduser()).resolve())
    return config


def main() -> None:
    parser = argparse.ArgumentParser(description="启动本地强化学习对局")
    parser.add_argument("--config", default="configs/train_ppo.yaml")
    parser.add_argument("--executable", default=None)
    parser.add_argument("--no-headless", action="store_true")
    args = parser.parse_args()
    config = load_launch_config(args.config)
    if args.executable:
        config.executable = args.executable
    if args.no_headless:
        config.headless = False
    launcher = GameLauncher(config)
    print("启动命令：")
    print(" ".join(launcher.command))
    launcher.start()
    try:
        print("游戏已启动。按 Ctrl+C 停止。")
        while launcher.process is not None and launcher.process.poll() is None:
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        launcher.stop()


def _slot_tuple(value: Any, *, fallback: tuple[int, ...]) -> tuple[int, ...]:
    if value is None:
        return fallback
    if isinstance(value, str):
        text = value.strip().lower()
        if text in {"", "none", "off"}:
            return ()
        value = [item.strip() for item in text.split(",") if item.strip()]
    if not isinstance(value, (list, tuple)):
        value = [value]
    result: list[int] = []
    for item in value:
        try:
            slot = int(item)
        except (TypeError, ValueError):
            continue
        if 0 <= slot < SLOT_COUNT and slot not in result:
            result.append(slot)
    return tuple(result)


def _alliance_tuple(
    value: Any,
    *,
    rl_slots: tuple[int, ...],
    ai_slots: tuple[int, ...],
) -> tuple[int, ...]:
    if value is None:
        result = [0] * SLOT_COUNT
        for slot in ai_slots:
            result[slot] = 1
        return tuple(result)
    parsed = _int_tuple(value)
    if len(parsed) != SLOT_COUNT or any(alliance < 0 or alliance >= SLOT_COUNT for alliance in parsed):
        raise ValueError("alliances 必须按四个角色给出，例如 [0, 0, 0, 1]。")
    return parsed


def _int_tuple(value: Any) -> tuple[int, ...]:
    if isinstance(value, str):
        value = [item.strip() for item in value.split(",") if item.strip()]
    if not isinstance(value, (list, tuple)):
        value = [value]
    result: list[int] = []
    for item in value:
        try:
            result.append(int(item))
        except (TypeError, ValueError):
            continue
    return tuple(result)


def _join_slots(slots: tuple[int, ...]) -> str:
    return ",".join(str(slot) for slot in slots)


def _time_scale(value: Any) -> float:
    try:
        parsed = float(value)
    except (TypeError, ValueError):
        return 1.0
    return min(64.0, max(1.0, parsed))


def _none_or_str(value: Any) -> str | None:
    return str(value) if value not in (None, "") else None


if __name__ == "__main__":
    main()
