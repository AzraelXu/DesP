#!/usr/bin/env python3
"""Start a new MD segment from the final frame of a completed MD project."""
from __future__ import print_function

import argparse
import fcntl
import hashlib
import json
import math
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import time
import uuid


LOCK_NAME = ".desmond-continue.lock"
REPEAT_VARS = (
    "REPEAT_ID", "REPEAT_OF", "REPEAT_START_FROM",
    "REPEAT_SOURCE_PROJECT", "REPEAT_SOURCE_MIN_CMS",
    "REPEAT_SOURCE_MIN_CMS_SHA256", "REPEAT_SOURCE_SEED",
    "REPEAT_SOURCE_SIGNATURE", "REPEAT_SELECTION_GB",
    "REPEAT_SELECTION_CUTOFF", "REPEAT_EXCLUDE_SEEDS",
)
EXTERNAL_SKIP = {
    "PROJECT_DIR", "SYSTEM_CONF", "SYSTEM_CONF_DIR", "SCH_WORK_ROOT",
    "PIPELINE_ROOT", "SCHRODINGER", "SCHRODINGER_TMPDIR", "GPU_LOCK_DIR",
    "QSUB", "QSTAT", "QDEL", "PBSNODES", "INPUT_STRUCTURE",
    "PREPARED_STRUCTURE", "MD_INPUT_CMS", "SCHRODINGER_LICENSE_FILE",
    "LM_LICENSE_FILE", "SCHRODINGER_HOSTS",
}


class ContinueError(Exception):
    pass


def read_vars(path, names=None):
    values = {}
    try:
        with open(path, "r") as handle:
            lines = handle.readlines()
    except (IOError, OSError) as exc:
        raise ContinueError("cannot read {}: {}".format(path, exc))
    for line in lines:
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        if text.startswith("export "):
            text = text[len("export "):].strip()
        if "=" not in text:
            continue
        key, raw = text.split("=", 1)
        key = key.strip()
        if names is not None and key not in names:
            continue
        try:
            parts = shlex.split(raw, comments=False)
        except ValueError:
            continue
        values[key] = " ".join(parts) if parts else ""
    return values


def write_json_atomic(path, value):
    parent = os.path.dirname(path)
    if not os.path.isdir(parent):
        os.makedirs(parent)
    tmp = "{}.tmp.{}".format(path, os.getpid())
    with open(tmp, "w") as handle:
        json.dump(value, handle, sort_keys=True, indent=2)
        handle.write("\n")
    os.replace(tmp, path)


def resolve_project(work_root, value):
    projects_root = os.path.join(work_root, "projects")
    all_projects = []
    if os.path.isdir(projects_root):
        for name in sorted(os.listdir(projects_root)):
            path = os.path.join(projects_root, name)
            if os.path.isfile(os.path.join(path, "project.resolved.conf")):
                all_projects.append(path)
    matches = set()
    if os.path.isdir(value):
        candidate = os.path.realpath(value)
        if os.path.isfile(os.path.join(candidate, "project.resolved.conf")):
            matches.add(candidate)
    for path in all_projects:
        if os.path.realpath(path) == os.path.realpath(value) or os.path.basename(path) == value:
            matches.add(os.path.realpath(path))
            continue
        frozen = read_vars(os.path.join(path, "project.resolved.conf"),
                           ("SYSTEM_NAME",))
        if frozen.get("SYSTEM_NAME") == value:
            matches.add(os.path.realpath(path))
    if not matches:
        raise ContinueError("project not found: {}".format(value))
    if len(matches) > 1:
        raise ContinueError("project argument is ambiguous: {} matches {}".format(
            value, ", ".join(sorted(matches))))
    return sorted(matches)[0]


def read_last_chemical_time(log_path):
    if not os.path.isfile(log_path):
        return None
    pattern = re.compile(br"Chemical time:\s+([0-9]+(?:\.[0-9]+)?)\s+ps")
    try:
        with open(log_path, "rb") as handle:
            data = handle.read()
    except (IOError, OSError):
        return None
    matches = pattern.findall(data)
    return float(matches[-1]) if matches else None


def active_job_ids(project, jobs):
    ids = []
    for key, value in jobs.items():
        if key.endswith("_JOB") and value:
            ids.append(value)
    return ids


def check_no_active_jobs(project, jobs):
    ids = active_job_ids(project, jobs)
    if not ids:
        return
    qstat = os.environ.get("QSTAT") or "qstat"
    if not shutil.which(qstat):
        raise ContinueError("cannot confirm that no jobs are active: qstat not found")
    try:
        proc = subprocess.Popen([qstat, "-f"] + ids, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
        out, _err = proc.communicate()
    except OSError as exc:
        raise ContinueError("cannot confirm that no jobs are active: {}".format(exc))
    states = re.findall(br"job_state\s*=\s*([A-Za-z])", out)
    active = sorted(set(s.decode("ascii").upper() for s in states) & set("QRHE"))
    if active:
        raise ContinueError("source project still has active jobs (state {})".format(
            ",".join(active)))
    if proc.returncode != 0 and not states:
        error_text = _err.decode("utf-8", "replace").lower()
        if "unknown job" not in error_text:
            raise ContinueError("cannot confirm that no jobs are active: qstat failed")


def source_is_complete(project, frozen):
    system = frozen.get("SYSTEM_NAME", "")
    target_ns = float(frozen.get("MD_TIME_NS", "0") or 0)
    if not system or target_ns <= 0:
        raise ContinueError("source project has no valid MD target")
    state = os.path.join(project, "state")
    if not os.path.isfile(os.path.join(state, "md.done")):
        raise ContinueError("source MD has no normal completion marker")
    md_dir = os.path.join(project, "desmond_md_job_{}".format(system))
    if os.path.exists(os.path.join(md_dir, "CHECKPOINT_WITH_RESTART_REQUESTED")):
        raise ContinueError("source MD is waiting for checkpoint resume")
    final_ps = read_last_chemical_time(os.path.join(md_dir, "{}.log".format(
        "desmond_md_job_{}".format(system))))
    if final_ps is None:
        raise ContinueError("cannot determine the source MD chemical time")
    target_ps = target_ns * 1000.0
    if final_ps < target_ps * 0.99:
        raise ContinueError(
            "source MD reached {:.1f} ps but its own target is {:.1f} ps; "
            "finish it with checkpoint resume first".format(final_ps, target_ps))
    jobs = read_vars(os.path.join(state, "jobs.env"))
    check_no_active_jobs(project, jobs)
    template = os.path.join(md_dir, "desmond_md_job_{}-in.cms".format(system))
    trajectory = os.path.join(md_dir, "desmond_md_job_{}_trj".format(system))
    if not os.path.isfile(template):
        raise ContinueError("source production input CMS not found: {}".format(template))
    if not os.path.isdir(trajectory):
        raise ContinueError("source production trajectory not found: {}".format(trajectory))
    return system, template, trajectory


def project_metadata(project):
    path = os.path.join(project, "state", "continuation.json")
    try:
        with open(path, "r") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else None
    except (IOError, OSError, ValueError):
        return None


def scan_all_projects(work_root):
    result = []
    root = os.path.join(work_root, "projects")
    if not os.path.isdir(root):
        return result
    for name in sorted(os.listdir(root)):
        path = os.path.join(root, name)
        if (os.path.isfile(os.path.join(path, "project.resolved.conf"))
                or os.path.isfile(os.path.join(path, "state", "continuation.json"))):
            result.append(os.path.realpath(path))
    return result


def lineage_for(source, frozen, meta):
    if meta and meta.get("base_system_name"):
        return (meta["base_system_name"], meta.get("lineage_id") or uuid.uuid4().hex,
                int(meta.get("continuation_index", 0)),
                float(meta.get("cumulative_ns", frozen.get("MD_TIME_NS", 0))))
    digest = hashlib.sha256(source.encode("utf-8")).hexdigest()[:16]
    return (frozen.get("SYSTEM_NAME", ""), "root-" + digest, 0,
            float(frozen.get("MD_TIME_NS", 0)))


def children_of(source, all_projects):
    children = []
    for path in all_projects:
        meta = project_metadata(path)
        if meta and os.path.realpath(meta.get("parent_project", "")) == source:
            children.append((path, meta))
    return children


def jobs_were_submitted(project):
    path = os.path.join(project, "state", "jobs.env")
    if not os.path.isfile(path):
        return False
    jobs = read_vars(path)
    return any(value for key, value in jobs.items() if key.endswith("_JOB"))


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def copy_external_inputs(project, source_conf, override_vars):
    copied = []
    source_dir = os.path.dirname(source_conf)
    for key, value in sorted(override_vars.items()):
        if key in EXTERNAL_SKIP or key.startswith("PBS_") or not value:
            continue
        candidate = value if os.path.isabs(value) else os.path.join(source_dir, value)
        if not os.path.isfile(candidate):
            continue
        # ASL and scalar strings are not files. Only copy values that are a
        # single path token and actually exist as regular files.
        if any(ch.isspace() for ch in value):
            continue
        dest = os.path.join(project, "inputs", "continuation", "files",
                            "{}_{}".format(key, os.path.basename(candidate)))
        if not os.path.isdir(os.path.dirname(dest)):
            os.makedirs(os.path.dirname(dest))
        shutil.copy2(candidate, dest)
        copied.append((key, dest))
    return copied


def build_conf(project, source, source_frozen, source_conf, target_name,
              segment_ns, seed, meta, start_cms):
    with open(source_conf, "r") as handle:
        text = handle.read()
    overrides = {
        "SYSTEM_NAME": target_name,
        "PROJECT_DIR": project,
        "INPUT_STRUCTURE": "",
        "PREPARED_STRUCTURE": "",
        "MD_INPUT_CMS": start_cms,
        "MD_TIME_NS": str(segment_ns),
        "MD_SEED": str(seed),
        "MMGBSA_START_FRAME": "",
        "MMGBSA_END_FRAME": "",
        "CONTINUATION_ID": meta["continuation_id"],
        "CONTINUATION_OF": meta["parent_system"],
        "CONTINUATION_BASE": meta["base_system_name"],
        "CONTINUATION_INDEX": str(meta["continuation_index"]),
        "PROJECT_ID": meta["project_id"],
    }
    for key in REPEAT_VARS:
        overrides[key] = ""
    external = copy_external_inputs(project, source_conf, source_frozen)
    for key, dest in external:
        overrides[key] = dest
    lines = [text.rstrip(), "", "# Continuation overrides"]
    for key in sorted(overrides):
        lines.append("export {}={}".format(key, shlex.quote(overrides[key])))
    conf = os.path.join(project, "system.conf")
    with open(conf, "w") as handle:
        handle.write("\n".join(lines) + "\n")
    return conf, external


def submit_project(project, conf):
    script = os.path.join(os.environ["PIPELINE_ROOT"], "scripts", "submit_system.sh")
    rc = subprocess.call(["bash", script, conf, "--from", "md"])
    return rc


def run_start_tool(template, trajectory, output, report):
    script = os.path.join(os.environ["PIPELINE_ROOT"], "tools",
                          "make_continuation_start.py")
    cmd = [os.path.join(os.environ.get("SCHRODINGER", "/opt/schrodinger2021-2"),
                        "run"), "python3", script,
           "--template", template, "--trjdir", trajectory,
           "--output", output, "--report", report]
    rc = subprocess.call(cmd)
    if rc != 0:
        raise ContinueError("could not build the start structure from the final frame")


def prepare_project(project, source, source_frozen, source_conf, target_name,
                    segment_ns, meta, template, trajectory, resume=False):
    parent = os.path.dirname(project)
    if not os.path.isdir(parent):
        os.makedirs(parent)
    if not resume:
        try:
            os.mkdir(project)
        except OSError:
            raise ContinueError("target project already exists: {}".format(project))
    for sub in ("inputs", "state", "logs", "results", "pbs"):
        path = os.path.join(project, sub)
        if not os.path.isdir(path):
            os.makedirs(path)
    with open(os.path.join(project, "state", "project_id"), "w") as handle:
        handle.write(meta["project_id"] + "\n")
    meta_path = os.path.join(project, "state", "continuation.json")
    meta["status"] = "preparing"
    write_json_atomic(meta_path, meta)
    start_dir = os.path.join(project, "inputs", "continuation")
    if not os.path.isdir(start_dir):
        os.makedirs(start_dir)
    start_cms = os.path.join(start_dir, "start.cms")
    report_path = os.path.join(project, "state", "continuation_start.json")
    if not (os.path.isfile(start_cms) and os.path.isfile(report_path)):
        run_start_tool(template, trajectory, start_cms, report_path)
    conf, external = build_conf(project, source, source_frozen, source_conf,
                                target_name, segment_ns, meta["seed"], meta,
                                start_cms)
    meta.update({
        "status": "prepared",
        "start_cms": start_cms,
        "start_sha256": sha256_file(start_cms),
        "config": conf,
        "external_inputs": external,
        "prepared_at": int(time.time()),
    })
    write_json_atomic(meta_path, meta)
    return conf


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Continue a completed MD from its final frame in a new project")
    parser.add_argument("project")
    parser.add_argument("--time", type=float, default=300.0,
                        help="length of the new segment in ns (default: 300)")
    parser.add_argument("--allow-branch", action="store_true",
                        help="allow another segment from a project that already has one")
    parser.add_argument("--dry-run", action="store_true",
                        help="validate and prepare the project without submitting")
    args = parser.parse_args(argv)

    if not math.isfinite(args.time) or args.time <= 0:
        raise ContinueError("--time must be a finite positive number of ns")
    if "SCH_WORK_ROOT" not in os.environ:
        raise ContinueError("SCH_WORK_ROOT is not set")
    work_root = os.path.realpath(os.environ["SCH_WORK_ROOT"])
    source = resolve_project(work_root, args.project)
    source_conf = os.path.join(source, "project.resolved.conf")
    frozen = read_vars(source_conf)
    system, template, trajectory = source_is_complete(source, frozen)
    interval = float(frozen.get("MD_TRAJ_INTERVAL_PS", "0") or 0)
    if interval > 0 and args.time * 1000.0 < interval:
        raise ContinueError("--time is shorter than one trajectory output interval")

    lock_path = os.path.join(work_root, LOCK_NAME)
    with open(lock_path, "a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        all_projects = scan_all_projects(work_root)
        meta = project_metadata(source)
        base, lineage_id, source_index, cumulative = lineage_for(
            source, frozen, meta)
        new_index = source_index + 1
        # Indexes belong to the lineage, not just the immediate parent. This
        # keeps continuing an older branch from colliding with a sibling.
        children = children_of(source, all_projects)
        for path in all_projects:
            other = project_metadata(path) or {}
            if other.get("lineage_id") == lineage_id:
                new_index = max(new_index,
                                int(other.get("continuation_index", 0)) + 1)
        target_name = "{}_c{}".format(base, new_index)
        target = os.path.join(work_root, "projects", target_name)
        resumable = None
        for child, child_meta in children:
            if (not args.allow_branch and child_meta.get("segment_ns") == args.time
                    and child_meta.get("status") in ("preparing", "prepared", "submit_failed")
                    and not jobs_were_submitted(child)):
                resumable = (child, child_meta)
        if children and not args.allow_branch and resumable is None:
            raise ContinueError(
                "{} already has continuation {}; continue the latest completed "
                "segment instead (or pass --allow-branch)".format(
                    system, ", ".join(os.path.basename(c) for c, _ in children)))

        source_snapshot = os.path.join(source, "system.conf.snapshot")
        if not os.path.isfile(source_snapshot):
            raise ContinueError("source system.conf.snapshot is missing")
        if resumable:
            target, existing_meta = resumable
            target_name = existing_meta.get("system_name", os.path.basename(target))
            conf = os.path.join(target, "system.conf")
            if not (os.path.isfile(conf)
                    and os.path.isfile(os.path.join(target, "inputs",
                                                    "continuation", "start.cms"))):
                # Finish a preparation interrupted before its files were written.
                conf = prepare_project(target, source, frozen, source_snapshot,
                                       target_name, args.time, existing_meta,
                                       template, trajectory, resume=True)
            else:
                existing_meta["status"] = "prepared"
                write_json_atomic(os.path.join(target, "state",
                                               "continuation.json"), existing_meta)
            new_meta = existing_meta
        else:
            new_meta = {
                "schema": 1,
                "project_id": uuid.uuid4().hex,
                "system_name": target_name,
                "base_system_name": base,
                "lineage_id": lineage_id,
                "parent_project": source,
                "parent_system": system,
                "continuation_index": new_index,
                "continuation_id": "c{}".format(new_index),
                "segment_ns": args.time,
                "cumulative_ns": cumulative + args.time,
                "seed": secrets.randbelow(2 ** 31 - 1) + 1,
                "created": int(time.time()),
            }
            conf = prepare_project(target, source, frozen, source_snapshot,
                                   target_name, args.time, new_meta, template,
                                   trajectory)
        if args.dry_run:
            print("Prepared {} ({} ns); not submitted".format(target, args.time))
            return 0
        rc = submit_project(target, conf)
        metadata_path = os.path.join(target, "state", "continuation.json")
        if rc == 0:
            new_meta["status"] = "submitted"
            new_meta["submitted_at"] = int(time.time())
            write_json_atomic(metadata_path, new_meta)
            print("Submitted continuation {} ({} ns, cumulative {:.1f} ns)".format(
                target_name, args.time, new_meta["cumulative_ns"]))
            return 0
        new_meta["status"] = "submit_failed"
        new_meta["submit_error"] = "submit_system.sh exited with status {}".format(rc)
        write_json_atomic(metadata_path, new_meta)
        if jobs_were_submitted(target):
            raise ContinueError(
                "submission stopped after some jobs were accepted; inspect "
                "state/jobs.env in {} before retrying".format(target))
        raise ContinueError(
            "submission failed before any job was accepted; retry the same "
            "command to resume {} (no duplicate project was created)".format(target))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ContinueError as exc:
        print("FATAL: {}".format(exc), file=sys.stderr)
        sys.exit(1)