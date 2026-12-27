"""Tests of network-perf.yml --tags cleanup on the control node, with a stand-in oc.

Run: python3 -m unittest discover -s ansible/tests -v
"""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ANSIBLE = Path(__file__).resolve().parents[1]

# One namespace per JSON file under FAKE_OC_STATE; only what the cleanup calls
FAKE_OC = '''#!/usr/bin/env python3
import json
import os
import sys

args = [a for a in sys.argv[1:] if not a.startswith("--request-timeout")]
if "--kubeconfig" in args:
    del args[args.index("--kubeconfig"):args.index("--kubeconfig") + 2]
state = os.environ["FAKE_OC_STATE"]
if args[:2] == ["get", "namespace"]:
    path = os.path.join(state, args[2] + ".json")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as saved:
            namespace = json.load(saved)
        print(namespace["metadata"]["uid"] if any(a.startswith("jsonpath") for a in args) else json.dumps(namespace))
elif args[:2] == ["delete", "--raw"]:
    path = os.path.join(state, args[2].rsplit("/", 1)[1] + ".json")
    with open(path, encoding="utf-8") as saved:
        uid = json.load(saved)["metadata"]["uid"]
    if json.load(sys.stdin)["preconditions"]["uid"] != uid:
        sys.exit("Error from server (Conflict)")
    os.remove(path)
else:
    sys.exit("stand-in oc: unexpected call " + " ".join(args))
'''

# Before the task that writes the run record starts: save what the journals hold, then INT
INTERRUPT_AT_RECORD = '''
import json
import os
import signal
import time

from ansible.plugins.callback import CallbackBase


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "aggregate"
    CALLBACK_NAME = "interrupt_at_record"
    CALLBACK_NEEDS_ENABLED = True

    def v2_playbook_on_task_start(self, task, is_conditional):
        if not task.get_name().endswith("Record this run"):
            return
        journals = os.environ["TEST_JOURNALS"]
        seen = {name: os.path.exists(os.path.join(journals, name, "invocation.json")) for name in os.listdir(journals)}
        with open(os.environ["TEST_SEEN"], "w", encoding="utf-8") as saved:
            json.dump(seen, saved)
        os.kill(os.getpid(), signal.SIGINT)
        time.sleep(60)
'''


class Cleanup(unittest.TestCase):
    def cleanup(self, root, env):
        """Run the cleanup tag for campaign c1."""
        return subprocess.run(
            ["ansible-playbook", "-i", "localhost,", "network-perf.yml", "--tags", "cleanup",
             "-e", "network_perf_campaign=c1", "-e", f"results_base_dir={root}/results", "-e", "microshift_version=test"],
            cwd=ANSIBLE, env=env, capture_output=True, text=True, check=False, timeout=600)

    def test_cleanup_interrupted_before_its_record_can_be_retried(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("bin", "callbacks", "cluster"):
                (root / name).mkdir()
            (root / "bin/oc").write_text(FAKE_OC)
            (root / "bin/oc").chmod(0o700)
            (root / "callbacks/interrupt_at_record.py").write_text(INTERRUPT_AT_RECORD)
            lock = root / "cluster/network-perf-lock.json"
            lock.write_text(json.dumps({"metadata": {"name": "network-perf-lock", "uid": "lock-uid", "labels": {
                "network-perf-campaign": "c1", "network-perf-token": "earlierrun", "network-perf-claim": "claim"}}}))
            # An interrupted benchmark of this host: ended (its PID now belongs to another process), lock left
            journals = root / "results/test/network-perf/c1/.invocations"
            earlier = journals / "earlierrun"
            earlier.mkdir(parents=True)
            (earlier / "invocation.json").write_text(json.dumps({
                "campaign": "c1", "token": "earlierrun",
                "hostname": Path("/proc/sys/kernel/hostname").read_text(encoding="ascii").strip(),
                "boot_id": Path("/proc/sys/kernel/random/boot_id").read_text(encoding="ascii").strip(),
                "uid": str(os.getuid()), "pid": str(os.getpid()), "start": "1"}))
            (earlier / "claim-fake.json").write_text(json.dumps(
                {"cluster": "fake", "kubeconfig": str(root / "kubeconfig.fake"), "claim": "claim"}))
            env = {**os.environ, "PATH": f"{root}/bin:{os.environ['PATH']}", "FAKE_OC_STATE": str(root / "cluster"),
                   "ANSIBLE_LOCAL_TEMP": str(root / "ansible-tmp")}
            seen_file = root / "seen.json"

            first = self.cleanup(root, {
                **env, "ANSIBLE_CALLBACK_PLUGINS": str(root / "callbacks"), "ANSIBLE_CALLBACKS_ENABLED": "interrupt_at_record",
                "TEST_JOURNALS": str(journals), "TEST_SEEN": str(seen_file)})
            self.assertTrue(seen_file.exists(), "the cleanup never reached its record:\n" + first.stdout + first.stderr)
            # At the interrupt the cleanup's journal existed without its record, under a hidden name only
            seen = json.loads(seen_file.read_text())
            started = {name: recorded for name, recorded in seen.items() if name != "earlierrun"}
            self.assertEqual(list(started.values()), [False], seen)
            self.assertTrue(next(iter(started)).startswith("."), seen)
            self.assertNotEqual(first.returncode, 0, first.stdout)
            self.assertEqual(sorted(path.name for path in journals.iterdir()), sorted(seen), first.stdout)
            self.assertFalse((journals / next(iter(started)) / "invocation.json").exists(), first.stdout)
            self.assertTrue(lock.exists(), first.stdout)

            second = self.cleanup(root, env)
            self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
            self.assertFalse(lock.exists(), second.stdout)
            self.assertTrue((earlier / "done").exists(), second.stdout)


if __name__ == "__main__":
    unittest.main()
