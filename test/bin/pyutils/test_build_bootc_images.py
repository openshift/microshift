from contextlib import ExitStack
import importlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch


GROUP = Path(__file__).resolve().parents[2] / "image-blueprints-bootc/el10/layer5-upgrade/group2"
FIXTURE = "rhel98-bootc-yminus2"
MIRROR = "registry.example/microshift"
EXPECTED_RPM = "5.0.3-1.el9"


class ContainerfileCacheTest(unittest.TestCase):
    def setUp(self):
        # The build wrapper normally supplies the paths before Python starts.
        with patch("common.get_env_var", return_value="/unused"):
            self.builder = importlib.import_module("build_bootc_images")

        stack = ExitStack()
        self.addCleanup(stack.close)
        self.output = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(patch.multiple(
            self.builder, create=True,
            BOOTC_IMAGE_DIR=str(self.output), IMAGEDIR=str(self.output), MIRROR_REGISTRY=MIRROR,
            YMINUS2_RELEASE_VERSION=EXPECTED_RPM, FORCE_REBUILD=False,
        ))
        stack.enter_context(patch.object(self.builder, "run_template_cmd", side_effect=self.render))
        stack.enter_context(patch("common.run_command"))
        stack.enter_context(patch("common.record_junit"))
        self.commands = stack.enter_context(patch("common.run_command_in_shell"))

    def render(self, source, destination, dry_run):
        shutil.copyfile(source, destination)

    def run_builder(self, image=FIXTURE):
        self.commands.reset_mock()
        self.builder.process_containerfile(GROUP, f"{image}.containerfile", dry_run=False)
        return [call.args[0] for call in self.commands.call_args_list]

    def assert_rebuild(self, commands):
        self.assertEqual(len(commands), 3, commands)
        inspect, build, push = commands
        self.assertEqual(inspect[:3], ["sudo", "skopeo", "inspect"])
        self.assertEqual(inspect[-1], f"docker://{MIRROR}/{FIXTURE}")
        self.assertEqual(build[:3], ["sudo", "podman", "build"])
        self.assertEqual(build[build.index("-f") + 1], str(self.output / f"{FIXTURE}.containerfile"))
        self.assertEqual(push[:3], ["sudo", "podman", "push"])
        self.assertEqual(push[-2:], [FIXTURE, f"{MIRROR}/{FIXTURE}"])

    def test_yminus2_containerfile_checks_and_labels_rpm_version(self):
        containerfile = (GROUP / f"{FIXTURE}.containerfile").read_text(encoding="utf-8")
        lines = [line.strip() for line in containerfile.splitlines()]
        version = '{{ env.Getenv "YMINUS2_RELEASE_VERSION" }}'
        rpm_query = "rpm -q --queryformat '%{version}-%{release}' microshift"
        self.assertIn(f'LABEL {self.builder.YMINUS2_RPM_VERSION_LABEL}="{version}"', lines)
        self.assertIn(f'test "$({rpm_query})" = "{version}" && \\', lines)

    def test_stale_image_is_replaced_and_next_build_reuses_it(self):
        self.commands.return_value = "4.22.24-1.el9"
        self.assert_rebuild(self.run_builder())

        # The next inspect sees the version published by the rebuilt image.
        self.commands.return_value = EXPECTED_RPM
        inspect, = self.run_builder()
        self.assertIn("--format", inspect)
        label_query = f'index .Labels "{self.builder.YMINUS2_RPM_VERSION_LABEL}"'
        self.assertIn(label_query, inspect[inspect.index("--format") + 1])
        self.assertEqual(inspect[-1], f"docker://{MIRROR}/{FIXTURE}")

    def test_different_rpm_release_for_the_same_version_is_rebuilt(self):
        self.commands.return_value = "5.0.3-2.el9"
        self.assert_rebuild(self.run_builder())

    def test_image_with_no_provenance_is_rebuilt(self):
        self.commands.return_value = ""
        self.assert_rebuild(self.run_builder())

    def test_missing_image_is_built(self):
        self.commands.side_effect = [subprocess.CalledProcessError(1, "skopeo inspect"), "", ""]
        self.assert_rebuild(self.run_builder())

    def test_force_rebuild_overrides_matching_provenance(self):
        self.commands.return_value = EXPECTED_RPM
        with patch.object(self.builder, "FORCE_REBUILD", True):
            self.assert_rebuild(self.run_builder())

    def test_other_cached_image_does_not_require_provenance(self):
        self.commands.return_value = ""
        inspect, = self.run_builder("rhel98-bootc-source")
        self.assertNotIn("--format", inspect)
        self.assertEqual(inspect[-1], f"docker://{MIRROR}/rhel98-bootc-source")
