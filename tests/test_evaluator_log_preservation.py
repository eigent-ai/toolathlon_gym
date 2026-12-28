"""Offline regression for evaluation output overwriting the saved task run."""
import asyncio
import json
import shlex
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path

from utils.data_structures.task_config import (
    Evaluation,
    Initialization,
    StopConditions,
    SystemPrompts,
    TaskConfig,
)
from utils.evaluation.evaluator import TaskEvaluator
from utils.roles.task_agent import TaskAgent, TaskStatus


# A local grader with the same CLI contract as the task evaluators. It writes
# its result to --res_log_file and exits nonzero on a failed evaluation.
GRADER = """
import argparse
import json
from pathlib import Path

parser = argparse.ArgumentParser()
for flag in ('res_log_file', 'agent_workspace', 'groundtruth_workspace', 'launch_time'):
    parser.add_argument('--' + flag, required=True)
args = parser.parse_args()
workspace = Path(args.agent_workspace)
count_path = workspace / 'calls.txt'
count = int(count_path.read_text()) + 1 if count_path.exists() else 1
count_path.write_text(str(count))
assert Path(args.groundtruth_workspace).is_dir()
assert args.launch_time == '2026-01-01 10:00:00 Thursday'
outcome = (workspace / 'outcome.txt').read_text()
if outcome == 'no-report':
    print('FAIL before report')
    raise SystemExit(1)
passed = outcome == 'pass'
Path(args.res_log_file).write_text(json.dumps({'success': passed, 'attempt': count}))
print('PASS' if passed else 'FAIL')
raise SystemExit(0 if passed else 1)
"""


class EvaluationLogPreservationTests(unittest.IsolatedAsyncioTestCase):
    def fixture(
        self, root, log_name="traj_log.json", *, task_status=TaskStatus.SUCCESS,
        outcome="pass", has_grader=True, grader_script=None,
    ):
        root.mkdir(parents=True, exist_ok=True)
        workspace = root / "workspace"
        groundtruth = root / "groundtruth"
        workspace.mkdir()
        groundtruth.mkdir()
        (workspace / "outcome.txt").write_text(outcome)
        script = grader_script or root / "grader.py"
        if grader_script is None:
            script.write_text(GRADER)
        log = root / log_name
        config = TaskConfig(
            task_dir="synthetic-task",
            task_root=str(root),
            task_str="Synthetic local evaluation",
            system_prompts=SystemPrompts(agent=None, user=None),
            initialization=Initialization(workspace=None, process_command=None),
            evaluation=Evaluation(
                groundtruth_workspace=str(groundtruth),
                evaluation_command=shlex.join([sys.executable, str(script)]) if has_grader else None,
            ),
            stop=StopConditions(),
            log_file=str(log),
            agent_workspace=str(workspace),
            launch_time="2026-01-01 10:00:00 Thursday",
        )
        TaskAgent(config, model=None)._save_log(
            task_status, datetime(2026, 1, 1, 10), agent_history=[{"role": "assistant", "content": "Synthetic tool work"}],
        )
        trajectory = root / "traj.json"
        return log, trajectory, workspace, log.read_bytes(), trajectory.read_bytes()

    async def evaluate_and_check_preservation(self, fixture, *, allow_resume=False):
        log, trajectory, _, original, original_trajectory = fixture
        result = await TaskEvaluator.evaluate_from_log_file(str(log), allow_resume=allow_resume)
        self.assertEqual(log.read_bytes(), original, "task run record must remain byte-for-byte unchanged")
        self.assertEqual(trajectory.read_bytes(), original_trajectory, "full conversation must remain unchanged")
        return result

    async def test_success_regrade_and_cached_resume_preserve_original_logs(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            root = Path(temp)
            fixture = self.fixture(root)
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertTrue(result["pass"])
            details = log.with_suffix(".evaluation.json")
            self.assertEqual(json.loads(details.read_text()), {"success": True, "attempt": 1})
            self.assertEqual(json.loads((root / "eval_res.json").read_text()), result)

            second = await self.evaluate_and_check_preservation(fixture, allow_resume=False)
            self.assertEqual(second, result)
            self.assertEqual(json.loads(details.read_text())["attempt"], 2)

            cached = await self.evaluate_and_check_preservation(fixture, allow_resume=True)
            self.assertEqual(cached, second)
            self.assertEqual((workspace / "calls.txt").read_text(), "2")

    async def test_failed_grader_preserves_logs_and_can_be_regraded(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            root = Path(temp)
            fixture = self.fixture(root, outcome="fail")
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertFalse(result["pass"])
            self.assertIn("FAIL", result["failure"])
            self.assertEqual(json.loads(log.with_suffix(".evaluation.json").read_text()), {"success": False, "attempt": 1})
            self.assertEqual(json.loads((root / "eval_res.json").read_text()), result)
            (workspace / "outcome.txt").write_text("pass")
            second = await self.evaluate_and_check_preservation(fixture)
            self.assertTrue(second["pass"])
            self.assertEqual(json.loads(log.with_suffix(".evaluation.json").read_text()), {"success": True, "attempt": 2})

    async def test_failed_regrade_without_report_does_not_keep_stale_details(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            fixture = self.fixture(Path(temp))
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertTrue(result["pass"])
            report = log.with_suffix(".evaluation.json")
            self.assertTrue(report.exists())

            (workspace / "outcome.txt").write_text("no-report")
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertFalse(result["pass"])
            self.assertIn("FAIL before report", result["failure"])
            self.assertFalse(report.exists())
            self.assertEqual(json.loads((log.parent / "eval_res.json").read_text()), result)

    async def test_custom_log_and_paths_containing_spaces(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            fixture = self.fixture(Path(temp) / "run with spaces", "custom record.json")
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertTrue(result["pass"])
            self.assertEqual(json.loads(log.with_suffix(".evaluation.json").read_text())["attempt"], 1)
            self.assertEqual((workspace / "calls.txt").read_text(), "1")

    async def test_real_file_only_graders_write_reports_without_clobbering_run(self):
        tasks = Path(__file__).resolve().parents[1] / "tasks" / "finalpool"
        for task in (
            "howtocook-event-menu-ppt",
            "sf-department-budget-ppt",
            "yf-sector-analysis-word",
        ):
            with self.subTest(task=task), tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
                # An intentionally empty workspace should fail evaluation. Test
                # log preservation and regrading, not the benchmark score.
                script = tasks / task / "evaluation" / "main.py"
                fixture = self.fixture(Path(temp), grader_script=script)
                log = fixture[0]
                for _ in range(2):
                    result = await self.evaluate_and_check_preservation(fixture)
                    self.assertFalse(result["pass"])
                    self.assertIn("FAIL", result["failure"])
                    self.assertFalse(json.loads(log.with_suffix(".evaluation.json").read_text())["success"])

    async def test_parallel_evaluations_keep_independent_logs_and_reports(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            passed = self.fixture(Path(temp) / "one", outcome="pass")
            failed = self.fixture(Path(temp) / "two", outcome="fail")
            first, second = await asyncio.gather(
                self.evaluate_and_check_preservation(passed),
                self.evaluate_and_check_preservation(failed),
            )
            self.assertTrue(first["pass"])
            self.assertFalse(second["pass"])
            for fixture, verdict in ((passed, True), (failed, False)):
                log = fixture[0]
                self.assertEqual(
                    json.loads(log.with_suffix(".evaluation.json").read_text()),
                    {"success": verdict, "attempt": 1},
                )
                self.assertEqual(
                    json.loads((log.parent / "eval_res.json").read_text())["pass"],
                    verdict,
                )

    async def test_non_success_task_does_not_invoke_grader(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            fixture = self.fixture(Path(temp), task_status=TaskStatus.FAILED)
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertIsNone(result["pass"])
            self.assertFalse((workspace / "calls.txt").exists())
            self.assertFalse(log.with_suffix(".evaluation.json").exists())

    async def test_task_without_grader_preserves_logs(self):
        with tempfile.TemporaryDirectory(prefix="toolathlon-eval-") as temp:
            fixture = self.fixture(Path(temp), has_grader=False)
            log, _, workspace, *_ = fixture
            result = await self.evaluate_and_check_preservation(fixture)
            self.assertTrue(result["pass"])
            self.assertFalse((workspace / "calls.txt").exists())
            self.assertFalse(log.with_suffix(".evaluation.json").exists())


if __name__ == "__main__":
    unittest.main()
