import math
import unittest
from pathlib import Path

from tank_rl.client import RLClient
from tank_rl.geometry import _projectile_wall_hit, projectile_path_prediction, wall_distance
from tank_rl.launcher import DEFAULT_GAME_PATH, load_launch_config


class LauncherTests(unittest.TestCase):
    def test_bundled_configs_select_game_project(self):
        for name in ("train_ppo", "evaluate"):
            with self.subTest(name=name):
                config = load_launch_config(f"configs/{name}.yaml")
                self.assertEqual(Path(config.game_path), DEFAULT_GAME_PATH)
                self.assertTrue((Path(config.game_path) / "project.godot").is_file())


class ObservationTests(unittest.TestCase):
    def test_after_tick_without_control_acknowledgements(self):
        client = RLClient()
        for tick in (7, 8, 9):
            client._pending.append({"type": "observation", "physics_tick": tick})
        self.assertEqual(client.wait_observation(after_tick=8)["physics_tick"], 9)

    def test_wait_for_applied_control_or_final_state(self):
        client = RLClient()
        for seq in (1, 2):
            client._pending.append({
                "type": "observation", "physics_tick": 8 + seq, "applied_controls": {"0": seq},
            })
        self.assertEqual(client.wait_observation(after_tick=8, controls={0: 2})["physics_tick"], 10)
        client._pending.append({"type": "observation", "physics_tick": 10, "phase": "round_finished"})
        self.assertEqual(client.wait_observation(after_tick=10, controls={0: 3})["phase"], "round_finished")


class ProjectileTests(unittest.TestCase):
    def test_bounce_matches_arena(self):
        walls = ((930, 24, 930, 624),)
        # 炮口 x=830，弹心在 x=924 反弹。车体测距仍使用墙的中心线。
        start = (830, 300)
        velocity = (420, 0)
        time, normal = _projectile_wall_hit(start, velocity, walls, 1.0, 6, 3)
        self.assertAlmostEqual(time, 94 / 420)
        self.assertEqual(normal, (-1, 0))
        self.assertEqual(wall_distance(start, (1, 0), walls, 200), 100)
        distance, time, incoming = projectile_path_prediction(start, velocity, 1, (800, 300), walls, 1)
        self.assertTrue(incoming)
        self.assertAlmostEqual(distance, 0)
        self.assertAlmostEqual(time, (94 + 124) / 420, delta=0.001)

    def test_wall_end_corner_and_miss(self):
        walls = ((10, 10, 30, 10),)
        time, normal = _projectile_wall_hit((0, 0), (1, 1), walls, 10, 4, 2)
        self.assertAlmostEqual(time, 8 - math.sqrt(2))
        self.assertAlmostEqual(normal[0], -math.sqrt(0.5))
        self.assertAlmostEqual(normal[1], -math.sqrt(0.5))
        self.assertIsNone(_projectile_wall_hit((0, 5), (1, 0), walls, 40, 4, 2))
        self.assertEqual(_projectile_wall_hit((40, 10), (-1, 0), walls, 10, 4, 2), (6, (1, 0)))

    def test_bounce_count_and_expiry(self):
        walls = ((0, 100, 200, 100), (0, 0, 200, 0))
        path = ((50, 50), (10, 100))
        target = (62, 10)
        distance, _, _ = projectile_path_prediction(*path, 2, target, walls, 1)
        self.assertLess(distance, 1)
        for lifetime, bounces in ((2, 0), (0.4, 1)):
            distance, _, _ = projectile_path_prediction(*path, lifetime, target, walls, bounces)
            self.assertGreater(distance, 40)


if __name__ == "__main__":
    unittest.main()
