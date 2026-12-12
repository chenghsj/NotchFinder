import json
import unittest
from unittest.mock import patch

import verify_release_ci as ci


def run(number, **changes):
    return dict({
        "id": number, "run_number": number, "event": "push", "head_sha": "abc",
        "display_title": "CI refs/tags/v1.2.3", "head_branch": "v1.2.3",
        "status": "completed", "conclusion": "success", "html_url": f"run-{number}",
    }, **changes)


def response(*runs):
    return json.dumps({"workflow_runs": runs})


class ReleaseCITests(unittest.TestCase):
    args = ("owner/project", "v1.2.3", "abc")

    @patch("verify_release_ci.subprocess.check_output")
    def test_ignores_other_refs_events_and_commits(self, api):
        api.return_value = response(
            run(1, head_branch="main", display_title="CI refs/heads/main"),
            run(2, head_sha="def"), run(3, event="pull_request"),
            run(4, display_title="CI refs/tags/v1.2.4"), run(5, head_branch="main"),
        )
        self.assertIsNone(ci.latest_run(*self.args))

    @patch("verify_release_ci.time.sleep")
    @patch("verify_release_ci.subprocess.check_output")
    def test_absent_tag_never_falls_back_to_main(self, api, sleep):
        api.return_value = response(run(1, head_branch="main"))
        with self.assertRaisesRegex(SystemExit, "No push CI run found"):
            ci.verify(*self.args)
        self.assertEqual(sleep.call_count, 9)

    @patch("verify_release_ci.time.sleep")
    @patch("verify_release_ci.subprocess.check_output")
    def test_accepts_tag_after_delayed_registration(self, api, sleep):
        api.side_effect = [response(), response(run(1, head_branch=None))]
        ci.verify(*self.args)
        sleep.assert_called_once_with(3)

    @patch("verify_release_ci.subprocess.check_output")
    def test_old_pass_does_not_hide_a_new_failure(self, api):
        api.return_value = response(run(1), run(2, conclusion="failure"), run(3, head_branch="main"))
        with self.assertRaisesRegex(SystemExit, "failure"):
            ci.verify(*self.args)

    @patch("verify_release_ci.subprocess.run")
    @patch("verify_release_ci.subprocess.check_output")
    def test_waits_for_latest_attempt_and_rechecks(self, api, watch):
        active = run(2, run_attempt=2, status="in_progress", conclusion=None)
        api.side_effect = [response(run(2), active), response(run(2, run_attempt=2))]
        ci.verify(*self.args)
        watch.assert_called_once_with(["gh", "run", "watch", "2", "--repo", self.args[0], "--exit-status"], check=True)
        api.side_effect = [response(active), response(run(2), run(3, conclusion="cancelled"))]
        with self.assertRaisesRegex(SystemExit, "cancelled"):
            ci.verify(*self.args)


if __name__ == "__main__":
    unittest.main()
