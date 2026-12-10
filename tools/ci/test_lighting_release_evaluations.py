"""Run with python3 -m unittest discover -s tools/ci -p test_lighting_release_evaluations.py."""
import unittest

from tools.ci.lighting_release_evaluations import CONTEXT, WORKFLOW, evaluated


class LightingReleaseTests(unittest.TestCase):
    def test_requires_the_trusted_workflow_and_exact_graded_inputs(self):
        repo, digest = "example/lighting", "1" * 64
        url = f"https://github.com/{repo}/actions/runs/123"
        status = dict(context=CONTEXT, state="success", description=digest, target_url=url)
        run = dict(path=WORKFLOW, head_branch="master", event="push", head_repository={"full_name": repo}, conclusion="success")
        job = dict(name=f"Grade lighting outcomes {digest}", conclusion="success")

        def evidence(status=status, run=run, job=job):
            data = {"commits/test/status?per_page=100": {"statuses": [status]}, "actions/runs/123": run,
                    "actions/runs/123/jobs?per_page=100": {"jobs": [job]}}
            return evaluated(repo, "test", digest, lambda repository, path: data[path])

        self.assertEqual(evidence(), url)
        self.assertIsNone(evidence(status={**status,"state":"failure"}))
        self.assertIsNone(evidence(status={**status,"description":"old"}))
        self.assertIsNone(evidence(status={**status,"target_url":"https://example.com/actions/runs/123"}))
        self.assertIsNone(evidence(run={**run,"event":"pull_request"}))
        self.assertIsNone(evidence(run={**run,"head_repository":{"full_name":"another/fork"}}))
        self.assertIsNone(evidence(run={**run,"conclusion":"skipped"}))
        self.assertIsNone(evidence(job={**job,"name":"Grade other inputs"}))
        self.assertIsNone(evidence(job={**job,"conclusion":"skipped"}))
