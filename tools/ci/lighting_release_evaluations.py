#!/usr/bin/env python3
"""Verify live lighting-model outcomes for the inputs being published."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ".github/workflows/lighting-evaluations.yml"
CONTEXT = "Lighting assistant live outcomes"
INPUTS = [
    WORKFLOW, "tools/ci/lighting_release_evaluations.py",
    "cloud/lighting-agent/src", "cloud/lighting-agent/eval",
    "cloud/lighting-agent/package.json", "cloud/lighting-agent/package-lock.json",
    "cloud/lighting-agent/wrangler.jsonc",
    "tools/app/supabase/functions/_shared/lighting_model.ts",
    "tools/app/supabase/functions/customer-assistant/lighting_tools.ts",
    "app/flutter/rhythm_app/assets/assistant_controls.json",
    "app/flutter/rhythm_app/lib/services/home_agent_catalog.dart",
    "app/flutter/rhythm_app/lib/services/home_agent_documents.dart",
    "os/rust/core/rhythm-os/src/assistant", "os/rust/core/rhythm-os/src/assistant.rs",
    "os/rust/core/rhythm-profile/src",
    "os/rust/core/rhythm-os/tests/scenarios/main.rs",
    "os/rust/core/rhythm-os/tests/scenarios/harness.rs",
    "os/rust/core/rhythm-os/tests/scenarios/scenario_assistant_evaluations.rs",
    "os/rust/core/rhythm-os/tests/scenarios/scenario_assistant_room_lighting.rs",
    "os/rust/core/rhythm-os/tests/scenarios/scenario_ha_manual_override.rs",
]


def git(*args):
    return subprocess.check_output(["git", "-C", ROOT, *args])


def fingerprint(revision):
    return hashlib.sha256(git("ls-tree", "-rz", revision, "--", *INPUTS)).hexdigest()


def last_input_commit(revision):
    return git("log", "--first-parent", "-1", "--format=%H", revision, "--", *INPUTS).decode().strip()


def read_api(repository, route):
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "rhythm-release"}
    if token := os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN"):
        headers["Authorization"] = f"Bearer {token}"
    request = Request(f"https://api.github.com/repos/{repository}/{route}", headers=headers)
    with urlopen(request, timeout=15) as response:
        return json.load(response)


def evaluated(repository, anchor, digest, read=read_api):
    # A status on the last relevant first-parent commit indexes the run even
    # when a push contains several commits. Verify the actual workflow and job.
    statuses = read(repository, f"commits/{anchor}/status?per_page=100")["statuses"]
    for status in statuses:
        if (status["context"], status["state"], status["description"]) != (CONTEXT, "success", digest):
            continue
        match = re.fullmatch(rf"https://github\.com/{re.escape(repository)}/actions/runs/(\d+)", status.get("target_url") or "")
        if not match:
            continue
        route = f"actions/runs/{match[1]}"
        run = read(repository, route)
        if (run["path"] != WORKFLOW or run["head_branch"] != "master" or
                run["event"] not in ("push", "workflow_dispatch") or
                run["head_repository"]["full_name"] != repository or run["conclusion"] != "success"):
            continue
        jobs = read(repository, f"{route}/jobs?per_page=100")["jobs"]
        if any(j["name"] == f"Grade lighting outcomes {digest}" and j["conclusion"] == "success" for j in jobs):
            return status["target_url"]
    return None


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--revision", default="HEAD")
    args.add_argument("--workflow-inputs", action="store_true")
    args.add_argument("--previous")
    options = args.parse_args()
    revision = git("rev-parse", "--verify", f"{options.revision}^{{commit}}").decode().strip()
    digest = fingerprint(revision)
    anchor = last_input_commit(revision)
    if options.workflow_inputs:
        previous_available = options.previous and set(options.previous) != {"0"} and subprocess.run(
            ["git","-C",ROOT,"cat-file","-e",f"{options.previous}^{{commit}}"], stderr=subprocess.DEVNULL
        ).returncode == 0
        changed = not previous_available or last_input_commit(options.previous) != anchor
        print(f"digest={digest}\nanchor={anchor}\nchanged={str(changed).lower()}")
        return
    if not git("ls-tree", revision, "--", WORKFLOW):
        if git("ls-tree",revision,"--","cloud/lighting-agent/src/contract.ts"):
            sys.exit("Contract-driven lighting requires the live evaluation workflow.")
        return  # Old release being promoted predates contract-driven lighting.
    if options.revision == "HEAD" and git("status", "--porcelain", "--", *INPUTS):
        sys.exit("Commit lighting evaluation inputs before publishing.")
    remote = git("remote", "get-url", "origin").decode().strip().removesuffix(".git")
    match = re.fullmatch(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([\w.-]+/[\w.-]+)", remote)
    if not match:
        sys.exit("Cannot resolve the product GitHub origin for lighting evaluation evidence.")
    if git("rev-parse", "--is-shallow-repository").strip() == b"true":
        sys.exit("Fetch product history before verifying the lighting evaluation revision (git fetch --unshallow origin).")
    if url := evaluated(match[1], anchor, digest):
        print(f"Lighting outcomes passed: {url}")
        return
    sys.exit(f"No passing trusted lighting evaluation for {digest}. Run Lighting evaluations on master before publishing.")


if __name__ == "__main__":
    main()
