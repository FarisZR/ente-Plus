"""Exercise the polling loop without a signed-in account or network."""
from contextlib import redirect_stderr
from io import StringIO
from types import SimpleNamespace
from unittest import TestCase
from unittest.mock import patch

import worker


def ready(pending=0, waiting=0, remaining=0):
    return 0, {
        "pendingJobs": pending,
        "waitingForImmich": waiting,
        "remaining": remaining,
    }


class PollingTests(TestCase):
    def events(self, *steps):
        events = []
        reports = iter(steps)

        def sync(args, publish_only):
            report = next(reports)
            self.assertEqual(args, [])
            events.append("publish" if publish_only else "full")
            return report

        def wait(seconds):
            self.assertEqual(seconds, 300)
            events.append("queues")

        def sleep(seconds):
            self.assertEqual(seconds, 300)
            events.append("sleep")

        with (
            patch.object(worker, "sync", sync),
            patch.object(worker, "wait_for_index", wait),
            patch.object(worker.time, "sleep", sleep),
            redirect_stderr(StringIO()),
            self.assertRaises(StopIteration),
        ):
            worker.run(300)
        return events

    def test_completed_batch_is_published_before_next(self):
        actual = self.events(ready(pending=3, remaining=2), ready(remaining=2), ready())
        self.assertEqual(actual, ["full", "queues", "publish", "full", "sleep"])

    def test_stalled_scan_does_not_hammer_ente(self):
        actual = self.events(ready(waiting=2), ready(waiting=2), ready(waiting=2), ready())
        self.assertEqual(actual, [
            "full", "queues", "publish", "sleep", "publish", "sleep", "publish", "sleep"
        ])

    def test_failure_does_not_spin_on_retry(self):
        actual = self.events(ready(pending=1), (1, {}), ready())
        self.assertEqual(actual, ["full", "queues", "publish", "sleep", "full", "sleep"])


class DiskTests(TestCase):
    def capacity(self, state_mib, library_mib):
        disks = [SimpleNamespace(free=mib * 1024**2) for mib in (state_mib, library_mib)]
        with (
            patch.dict(worker.os.environ, {"WORKER_MIN_FREE_GIB": "5", "WORKER_BATCH_SIZE": "1000"}),
            patch.object(worker.shutil, "disk_usage", side_effect=disks),
        ):
            return worker.batch_capacity()

    def test_limit_downloads_on_either_filesystem(self):
        self.assertEqual(self.capacity(6000, 100000), 220)
        self.assertEqual(self.capacity(100000, 5124), 1)
        self.assertEqual(self.capacity(100000, 5000), 0)
        self.assertEqual(self.capacity(100000, 100000), 1000)

    def test_reconcile_and_report_low_disk_without_busy_loop(self):
        process = SimpleNamespace(returncode=0, stdout='{"remaining": 1}')
        with (
            patch.object(worker, "batch_capacity", return_value=0),
            patch.object(worker.subprocess, "run", return_value=process) as run,
            redirect_stderr(StringIO()),
            patch("builtins.print"),
        ):
            self.assertEqual(worker.sync([])[0], 2)
            command = run.call_args.args[0]
            self.assertEqual(command[command.index("--batch-size") + 1], "0")
            self.assertEqual(worker.sync([], publish_only=True)[0], 0)


class RecoveryTests(TestCase):
    def test_backup_commands_use_the_paired_account_without_starting_recognition(self):
        for args in (["export", "/state/current.backup"],
                     ["export", "/state/old.backup", "--legacy-library", "/library"],
                     ["restore", "/state/current.backup"]):
            with (
                self.subTest(command=args[0]),
                patch.object(worker.os, "umask"),
                patch.object(worker.sys, "argv", ["worker.py", *args]),
                patch.object(worker, "require_setup") as authorize,
                patch.object(worker, "provision") as provision,
                patch.object(worker.os, "execvp", side_effect=SystemExit) as execute,
                self.assertRaises(SystemExit),
            ):
                try:
                    worker.main()
                finally:
                    authorize.assert_called_once_with()
                    provision.assert_not_called()
                    execute.assert_called_once_with(
                        "ente", ["ente", "photos", "enhanced-people", *args])
