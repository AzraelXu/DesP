#!/usr/bin/env python3
"""Select round-0 compounds and submit independent repeat MD runs.

Usage:
    desmond-repeat --dry-run                 # all round-0 compounds
    desmond-repeat                           # all round-0 compounds
    desmond-repeat --gb-cutoff -100 --dry-run
    desmond-repeat --gb-cutoff -100
    desmond-repeat --gb-cutoff -100 --repeat-id r1 --max-parallel 2

Without ``--gb-cutoff`` every round-0 compound in the work root that has the
required start files is repeated; no MM-GBSA result is required. With
``--gb-cutoff`` the command reads the round-0 per-project
``results/mmgbsa_summary.json`` (falling back to the raw Prime CSV), keeps
compounds with mean ``r_psp_MMGBSA_dG_Bind <= cutoff`` kcal/mol, writes a
repeat system config, copies the round-0 minimized CMS as the MD start point,
and calls the existing ``submit_system.sh <conf> --from md`` chain. Round-0
data is never written.

Python 3.6 compatible, standard library only.
"""

import argparse
import csv
import fcntl
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
from typing import Dict, List, Optional, Tuple

import sch_ui
import repeat_selection as selection

LOCK_NAME = ".desmond-repeat.lock"
QSTAT_RETRY_DELAYS = (5, 15)


class RepeatError(Exception):
    """A user-facing error that stops the current invocation cleanly."""


def _timestamp() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")


def _command_exists(command: str) -> bool:
    if os.path.sep in command:
        return os.path.isfile(command) and os.access(command, os.X_OK)
    return shutil.which(command) is not None


def _write_new_file(path: str, content: str) -> None:
    """Create a file atomically; refuse to overwrite an existing path."""
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
    except Exception:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise


def _write_json(path: str, data: Dict) -> None:
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    tmp = "{}.tmp.{}".format(path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def _read_jobs_env(project_dir: str) -> Dict[str, str]:
    values = {}
    path = os.path.join(project_dir, "state", "jobs.env")
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                text = line.strip()
                if not text or text.startswith("#") or "=" not in text:
                    continue
                key, value = text.split("=", 1)
                values[key.strip()] = value.strip()
    except OSError:
        pass
    return values


def _read_repeat_json(project_dir: str) -> Optional[Dict]:
    path = os.path.join(project_dir, "state", "repeat.json")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _copy_with_sha(source: str, dest: str) -> str:
    """Copy source to dest atomically, verify sha256, and return the digest."""
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    expected = selection.file_sha256(source)
    tmp = "{}.tmp.{}".format(dest, os.getpid())
    try:
        shutil.copy2(source, tmp)
        actual = selection.file_sha256(tmp)
        if actual != expected:
            raise RepeatError(
                "checksum mismatch while copying {} -> {} ({} != {})".format(
                    source, dest, actual, expected))
        os.replace(tmp, dest)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass
    return expected


def _min_cms_path(project_dir: str, system: str) -> str:
    return os.path.join(
        project_dir, "desmond_min_job_{}".format(system),
        "desmond_min_job_{}-out.cms".format(system))


def _repeat_meta(item: Dict, work_root: str, overrides: Dict[str, str],
                 cutoff: Optional[float], status: str, created_at: str) -> Dict:
    candidate = item["candidate"]
    return {
        "schema": 1,
        "tool": "desmond-repeat",
        "status": status,
        "repeat_id": item["repeat_id"],
        "system_name": item["system"],
        "repeat_of": candidate["system_name"],
        "base_project": candidate["project_dir"],
        "start_from": "md",
        "request_fingerprint": item["fingerprint"],
        "source": {
            "min_cms": candidate["min_cms"],
            "min_cms_sha256": item["start_sha256"],
            "input_structure": candidate["structure"],
            "selection_mean_gb_kcal_mol": item["mean"],
            "selection_sem_kcal_mol": item["sem"],
            "selection_frames": item["n"],
            "selection_cutoff_kcal_mol": cutoff,
            "source_seed": candidate["values"].get("MD_SEED", ""),
            "source_signature": candidate["values"].get("SIGNATURE", ""),
        },
        "overrides": overrides,
        "config_path": item["conf"],
        "config_sha256": "",
        "run_id": "",
        "jobs": {},
        "created_at": created_at,
        "updated_at": _timestamp(),
    }


def prepare_target(item: Dict, work_root: str, overrides: Dict[str, str],
                   cutoff: Optional[float], conf_content: str) -> None:
    """Create (or resume) the repeat project directory without overwriting."""
    system = item["system"]
    target = item["target_dir"]
    projects_root = os.path.join(work_root, "projects")
    now = _timestamp()

    if item["action"] == "resume":
        meta = _read_repeat_json(target) or {}
        if not meta:
            raise RepeatError(
                "cannot resume {}: state/repeat.json is missing or unreadable".format(target))
        expected = _min_cms_path(target, system)
        source = item["candidate"]["min_cms"]
        if os.path.isfile(expected):
            actual = selection.file_sha256(expected)
            if actual != item["start_sha256"]:
                raise RepeatError(
                    "resume refuses to overwrite {}: sha256 {} != source {}".format(
                        expected, actual, item["start_sha256"]))
        else:
            _copy_with_sha(source, expected)
        if not os.path.isfile(item["conf"]):
            _write_new_file(item["conf"], conf_content)
        meta.update({
            "status": "prepared",
            "updated_at": now,
            "config_path": item["conf"],
            "config_sha256": selection.file_sha256(item["conf"]),
        })
        _write_json(os.path.join(target, "state", "repeat.json"), meta)
        return

    # Fresh target: build in a hidden staging directory and rename atomically.
    staging = os.path.join(
        projects_root, ".repeat-tmp.{}.{}.{}".format(system, item["repeat_id"], os.getpid()))
    if os.path.lexists(staging):
        raise RepeatError("staging path already exists: {}".format(staging))
    os.makedirs(os.path.join(staging, "state"), exist_ok=False)
    try:
        meta = _repeat_meta(item, work_root, overrides, cutoff, "preparing", now)
        _write_json(os.path.join(staging, "state", "repeat.json"), meta)

        expected_cms = _min_cms_path(staging, system)
        _copy_with_sha(item["candidate"]["min_cms"], expected_cms)

        if os.path.lexists(target):
            raise RepeatError("target appeared while preparing: {}".format(target))
        os.rename(staging, target)
        staging = ""
    finally:
        if staging and os.path.isdir(staging):
            shutil.rmtree(staging, ignore_errors=True)

    _write_new_file(item["conf"], conf_content)
    meta = _read_repeat_json(target) or meta
    meta.update({
        "status": "prepared",
        "updated_at": _timestamp(),
        "config_path": item["conf"],
        "config_sha256": selection.file_sha256(item["conf"]),
    })
    _write_json(os.path.join(target, "state", "repeat.json"), meta)


def submit_item(item: Dict, pipeline_root: str) -> Tuple[bool, Dict[str, str], str]:
    submit_script = os.path.join(pipeline_root, "scripts", "submit_system.sh")
    if not os.path.isfile(submit_script):
        raise RepeatError("submit_system.sh not found: {}".format(submit_script))
    command = ["bash", submit_script, item["conf"], "--from", "md"]
    try:
        proc = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            universal_newlines=True)
    except OSError as exc:
        return False, {}, "cannot run {}: {}".format(submit_script, exc)
    if proc.stdout:
        print(proc.stdout.rstrip())
    jobs = _read_jobs_env(item["target_dir"])
    if proc.returncode != 0:
        return False, jobs, "submit_system.sh exited {}".format(proc.returncode)
    return True, jobs, ""


def _qstat_parse(text: str, field: str) -> str:
    match = re.search(r"^[ \t]*{}[ \t]*=[ \t]*(\S+)".format(re.escape(field)),
                      text, re.MULTILINE)
    return match.group(1) if match else ""


def _qstat_query(qstat: str, job_id: str) -> Tuple[str, str, str]:
    """Return (state, exit_status, error). error is empty on success."""
    last_error = ""
    for attempt in range(len(QSTAT_RETRY_DELAYS) + 1):
        try:
            proc = subprocess.run(
                [qstat, "-f", job_id], stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, universal_newlines=True)
        except OSError as exc:
            last_error = "cannot run {}: {}".format(qstat, exc)
        else:
            output = proc.stdout or ""
            if proc.returncode != 0 and "Unknown Job Id" in output:
                return "unknown", "", ""
            if proc.returncode == 0:
                return (_qstat_parse(output, "job_state"),
                        _qstat_parse(output, "exit_status"), "")
            last_error = "qstat -f {} failed (rc={}): {}".format(
                job_id, proc.returncode, " ".join(output.split())[:300])
        if attempt < len(QSTAT_RETRY_DELAYS):
            time.sleep(QSTAT_RETRY_DELAYS[attempt])
    return "", "", last_error


def _repeat_project_dirs(work_root: str) -> List[str]:
    projects_root = os.path.join(work_root, "projects")
    try:
        names = sorted(os.listdir(projects_root))
    except OSError:
        return []
    result = []
    for name in names:
        if name.startswith("."):
            continue
        project_dir = os.path.join(projects_root, name)
        if not os.path.isdir(project_dir):
            continue
        values, error = selection.read_frozen_vars(
            os.path.join(project_dir, "project.resolved.conf"),
            ("REPEAT_ID", "REPEAT_OF"))
        if error or not values.get("REPEAT_ID"):
            continue
        result.append(project_dir)
    return result


def _chain_is_active(states: Dict[str, str], exits: Dict[str, str]) -> Tuple[bool, str]:
    md_state = states.get("MD_JOB", "")
    downstream = [states.get(key, "") for key in ("ANALYSIS_JOB", "MMGBSA_JOB")]
    if md_state in ("Q", "R", "H"):
        return True, ""
    if md_state == "C":
        md_exit = exits.get("MD_JOB", "")
        if md_exit not in ("", "0"):
            if "H" in downstream:
                return False, "md failed; ignoring orphan held downstream jobs"
            return False, ""
        return any(state in ("Q", "R") for state in downstream), ""
    # Unknown/purged md: only explicit running/queued downstream counts.
    return any(state in ("Q", "R") for state in downstream), ""


def count_active_chains(work_root: str, qstat: str,
                        warned: Optional[set] = None) -> int:
    active = 0
    warned = warned if warned is not None else set()
    for project_dir in _repeat_project_dirs(work_root):
        jobs = _read_jobs_env(project_dir)
        if not jobs:
            continue
        states = {}
        exits = {}
        for key in ("MD_JOB", "ANALYSIS_JOB", "MMGBSA_JOB"):
            job_id = jobs.get(key, "")
            if not job_id:
                continue
            state, exit_status, error = _qstat_query(qstat, job_id)
            if error:
                raise RepeatError(error)
            states[key] = state
            exits[key] = exit_status
        is_active, warning = _chain_is_active(states, exits)
        if is_active:
            active += 1
        if warning and project_dir not in warned:
            warned.add(project_dir)
            sch_ui.warn("{}: {}".format(os.path.basename(project_dir), warning))
    return active


def wait_for_slot(work_root: str, qstat: str, max_parallel: int,
                  poll_sec: int, warned: set) -> None:
    if max_parallel <= 0:
        return
    while True:
        active = count_active_chains(work_root, qstat, warned)
        if active < max_parallel:
            return
        sch_ui.info(
            "{} repeat chain(s) active (cap {}); waiting {}s ...".format(
                active, max_parallel, poll_sec))
        time.sleep(poll_sec)


def _submit_command(pipeline_root: str, conf_path: str) -> str:
    import shlex
    return "bash {} {} --from md".format(
        shlex.quote(os.path.join(pipeline_root, "scripts", "submit_system.sh")),
        shlex.quote(conf_path))


def print_plan(plan: Dict, work_root: str, cutoff: Optional[float], start_repeat: str,
               policy: Optional[str], pipeline_root: str, dry_run: bool) -> None:
    sch_ui.rule("=" * 78)
    sch_ui.header("{}: desmond-repeat".format("DRY RUN" if dry_run else "PLAN"))
    sch_ui.kv("work root", work_root, 12, indent=2)
    if cutoff is None:
        sch_ui.kv("selection", "all round-0 compounds (no GB cutoff)", 12, indent=2)
    else:
        sch_ui.kv("GB cutoff", "{:.2f} kcal/mol (mean dG <= cutoff)".format(cutoff),
                  12, indent=2)
    sch_ui.kv("start id", start_repeat, 12, indent=2)
    sch_ui.kv("existing", policy or "next for repeats / error for foreign paths", 12, indent=2)
    sch_ui.rule("-" * 78)

    for item in plan["selected"]:
        candidate = item["candidate"]
        if item["mean"] is None:
            metrics = "no MM-GBSA result"
        else:
            metrics = "mean={:.2f} +/- {:.2f} kcal/mol  frames={}".format(
                item["mean"],
                item["sem"] if item["sem"] is not None else float("nan"),
                item["n"])
        sch_ui.emit("DRY-RUN" if dry_run else "INFO",
                    "[{}] {}  {}  -> {}".format(
                        "DRY-RUN" if dry_run else "SELECT", candidate["system_name"],
                        metrics, item["repeat_id"]))
        sch_ui.kv("start CMS", "{} (round-0, read-only)".format(candidate["min_cms"]),
                  10, indent=4)
        sch_ui.kv("structure", "{} (round-0, read-only)".format(candidate["structure"]),
                  10, indent=4)
        sch_ui.kv("target", item["target_dir"], 10, indent=4)
        sch_ui.kv("config", item["conf"], 10, indent=4)
        sch_ui.kv("submit", _submit_command(pipeline_root, item["conf"]), 10, indent=4)
        if item["action"] == "resume":
            sch_ui.kv("action", "resume interrupted preparation", 10, indent=4)

    for item in plan["excluded"]:
        print("  [EXCLUDED] {}: mean {:.2f} > cutoff {:.2f}".format(
            item["compound"], item["mean"], cutoff))
    for item in plan["skipped"]:
        sch_ui.emit("SKIP", "[SKIP]     {}: {}".format(item["compound"], item["reason"]))
    for item in plan["conflicts"]:
        sch_ui.emit_out("ERROR", "[CONFLICT] {}: {}".format(item["compound"], item["reason"]))

    sch_ui.rule("-" * 78)
    print("  selected: {}   excluded: {}   skipped: {}   conflicts: {}".format(
        len(plan["selected"]), len(plan["excluded"]),
        len(plan["skipped"]), len(plan["conflicts"])))
    sch_ui.rule("=" * 78)


def _write_selection_manifest(path: str, plan: Dict, cutoff: Optional[float],
                              pipeline_root: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow([
            "status", "compound", "repeat_id", "target_system", "target_project",
            "target_conf", "mean_dg_kcal_mol", "sem", "n_frames", "gb_source",
            "source_project", "start_cms", "submit_command", "reason",
        ])
        for item in plan["selected"]:
            candidate = item["candidate"]
            gb = candidate.get("gb") or {}
            writer.writerow([
                "selected", candidate["system_name"], item["repeat_id"], item["system"],
                item["target_dir"], item["conf"],
                "" if item["mean"] is None else "{:.6f}".format(item["mean"]),
                "" if item["sem"] is None else "{:.6f}".format(item["sem"]),
                "" if item["n"] is None else item["n"],
                gb.get("source_path", ""),
                candidate["project_dir"], candidate["min_cms"],
                _submit_command(pipeline_root, item["conf"]), item["reason"],
            ])
        for item in plan["excluded"]:
            writer.writerow([
                "excluded_below_cutoff", item["compound"], "", "", "", "",
                "{:.6f}".format(item["mean"]),
                "" if item["sem"] is None else "{:.6f}".format(item["sem"]),
                item["n"], item["source"], "", "", "",
                "mean dG above cutoff {:.2f}".format(cutoff),
            ])
        for item in plan["skipped"]:
            writer.writerow([
                "skipped", item["compound"], "", "", "", "", "", "", "", item["source"],
                "", "", "", item["reason"],
            ])
        for item in plan["conflicts"]:
            writer.writerow([
                "conflict", item["compound"], "", "", "", "", "", "", "", "", "", "", "",
                item["reason"],
            ])


def _write_submitted_manifest(path: str, rows: List[Dict]) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow([
            "timestamp", "status", "compound", "repeat_id", "target_system",
            "target_project", "target_conf", "run_id", "md_job", "analysis_job",
            "mmgbsa_job", "reason",
        ])
        for row in rows:
            writer.writerow([
                row["timestamp"], row["status"], row["compound"], row["repeat_id"],
                row["system"], row["target_dir"], row["conf"], row["run_id"],
                row["MD_JOB"], row["ANALYSIS_JOB"], row["MMGBSA_JOB"], row["reason"],
            ])


def parse_args(argv: List[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Select round-0 compounds by MM-GBSA and submit repeat MD runs.",
        allow_abbrev=False,
    )
    parser.add_argument("--gb-cutoff", type=float, default=None,
                        help="Keep compounds with mean dG_bind <= CUTOFF kcal/mol. "
                             "Omit to repeat every round-0 compound in the work root "
                             "that has its start files (no MM-GBSA required).")
    parser.add_argument("--repeat-id", default="r1",
                        help="Starting repeat id (default: r1; must look like rN).")
    parser.add_argument("--dry-run", action="store_true",
                        help="Print the selection and submission plan; write nothing.")
    parser.add_argument("--on-existing", choices=("next", "skip", "error"), default=None,
                        help="Collision policy. Default: next for repeat-owned targets, "
                             "error for foreign/pre-existing paths.")
    parser.add_argument("--max-parallel", type=int, default=0,
                        help="Maximum active repeat chains (0 = unlimited; default 0).")
    parser.add_argument("--poll-sec", type=int, default=300,
                        help="Seconds between qstat checks with --max-parallel.")
    parser.add_argument("--override", action="append", default=[], metavar="KEY=VALUE",
                        help="Override a scientific parameter (pilot/testing only).")
    args = parser.parse_args(argv)
    if args.gb_cutoff is not None and not math.isfinite(args.gb_cutoff):
        parser.error("--gb-cutoff must be a finite number")
    if not selection.REPEAT_ID_RE.match(args.repeat_id):
        parser.error("--repeat-id must look like r1, r2, ...")
    if args.max_parallel < 0:
        parser.error("--max-parallel must be >= 0")
    if args.poll_sec < 1:
        parser.error("--poll-sec must be >= 1")
    return args


def main(argv: Optional[List[str]] = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    raw = sch_ui.extract_color_arg(raw)
    args = parse_args(raw)

    work_root = os.environ.get("SCH_WORK_ROOT", "").strip()
    if not work_root:
        sch_ui.fatal("SCH_WORK_ROOT is not set; run through desmond-repeat")
        return 2
    pipeline_root = os.environ.get("PIPELINE_ROOT", "").strip()
    if not pipeline_root:
        pipeline_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

    try:
        overrides = selection.parse_overrides(args.override)
        start_number = int(args.repeat_id[1:])
        plan = selection.build_plan(
            work_root, args.gb_cutoff, start_number, args.on_existing, overrides)
    except selection.SelectionError as exc:
        sch_ui.fatal(str(exc))
        return 2

    for item in plan["selected"]:
        item["cutoff"] = args.gb_cutoff
    print_plan(plan, work_root, args.gb_cutoff, args.repeat_id, args.on_existing,
               pipeline_root, args.dry_run)

    if plan["conflicts"] and args.on_existing != "skip":
        sch_ui.error("refusing to continue with target conflicts; nothing was written")
        return 2
    if args.dry_run:
        return 0

    if overrides:
        sch_ui.warn(
            "scientific overrides differ from round 0: {}".format(
                ", ".join("{}={}".format(k, v) for k, v in sorted(overrides.items()))))

    qstat = os.environ.get("QSTAT", "qstat") or "qstat"
    if args.max_parallel > 0 and not _command_exists(qstat):
        sch_ui.fatal("--max-parallel requires qstat ({} not found)".format(qstat))
        return 2

    repeats_dir = os.path.join(work_root, "repeats")
    os.makedirs(repeats_dir, exist_ok=True)
    stamp = "{}_{}".format(time.strftime("%Y%m%d_%H%M%S"), os.getpid())
    selection_path = os.path.join(repeats_dir, "selection.{}.csv".format(stamp))
    submitted_path = os.path.join(repeats_dir, "submitted.{}.csv".format(stamp))

    lock_path = os.path.join(repeats_dir, LOCK_NAME)
    lock_handle = open(lock_path, "w")
    try:
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock_handle.close()
        sch_ui.fatal("another desmond-repeat invocation is running (lock: {})".format(
            lock_path))
        return 2

    try:
        _write_selection_manifest(selection_path, plan, args.gb_cutoff, pipeline_root)
        sch_ui.info("selection manifest: {}".format(selection_path))

        submitted_rows = []
        warned = set()
        deferred = []
        failed = 0
        try:
            for item in plan["selected"]:
                wait_for_slot(work_root, qstat, args.max_parallel, args.poll_sec, warned)
                candidate = item["candidate"]
                sch_ui.header("Submitting {} ({})".format(item["system"], item["repeat_id"]))
                try:
                    conf_content = selection.render_repeat_conf(
                        work_root, item, overrides, _timestamp())
                    prepare_target(
                        item, work_root, overrides, args.gb_cutoff, conf_content)
                    ok, jobs, reason = submit_item(item, pipeline_root)
                except (RepeatError, OSError, selection.SelectionError) as exc:
                    ok, jobs, reason = False, {}, str(exc)

                meta_path = os.path.join(item["target_dir"], "state", "repeat.json")
                meta = _read_repeat_json(item["target_dir"])
                if meta is not None:
                    meta.update({
                        "status": "submitted" if ok else "submit_failed",
                        "updated_at": _timestamp(),
                        "run_id": jobs.get("RUN_ID", ""),
                        "jobs": {key: jobs.get(key, "") for key in
                                 ("MD_JOB", "ANALYSIS_JOB", "MMGBSA_JOB")},
                    })
                    try:
                        _write_json(meta_path, meta)
                    except OSError:
                        pass
                submitted_rows.append({
                    "timestamp": _timestamp(),
                    "status": "submitted" if ok else "failed",
                    "compound": candidate["system_name"],
                    "repeat_id": item["repeat_id"],
                    "system": item["system"],
                    "target_dir": item["target_dir"],
                    "conf": item["conf"],
                    "run_id": jobs.get("RUN_ID", ""),
                    "MD_JOB": jobs.get("MD_JOB", ""),
                    "ANALYSIS_JOB": jobs.get("ANALYSIS_JOB", ""),
                    "MMGBSA_JOB": jobs.get("MMGBSA_JOB", ""),
                    "reason": reason,
                })
                if ok:
                    sch_ui.ok("submitted {} run_id={}".format(
                        item["system"], jobs.get("RUN_ID", "?")))
                else:
                    failed += 1
                    sch_ui.error("submission failed for {}: {}".format(
                        item["system"], reason or "unknown error"))
                    if jobs:
                        sch_ui.warn("partial jobs: {} (cancel with qdel if needed)".format(
                            " ".join(sorted(v for v in jobs.values()
                                            if v and v.isdigit()))))
        except RepeatError as exc:
            sch_ui.error(str(exc))
            submitted_names = {row["target_dir"] for row in submitted_rows}
            for item in plan["selected"]:
                if item["target_dir"] not in submitted_names:
                    deferred.append(item)
            failed += 1

        if deferred:
            sch_ui.warn(
                "{} compound(s) deferred after a qstat failure; rerun the same command".format(
                    len(deferred)))

        try:
            _write_submitted_manifest(submitted_path, submitted_rows)
            sch_ui.info("submission manifest: {}".format(submitted_path))
        except OSError as exc:
            sch_ui.warn("cannot write submission manifest {}: {}".format(
                submitted_path, exc))

        submitted = [row for row in submitted_rows if row["status"] == "submitted"]
        sch_ui.rule("=" * 78)
        sch_ui.header("desmond-repeat summary")
        sch_ui.kv("selected", len(plan["selected"]), 11, indent=2)
        sch_ui.kv("submitted", len(submitted), 11, indent=2)
        sch_ui.kv("failed", failed, 11, indent=2)
        sch_ui.kv("deferred", len(deferred), 11, indent=2)
        sch_ui.kv("skipped", len(plan["skipped"]), 11, indent=2)
        sch_ui.kv("excluded", len(plan["excluded"]), 11, indent=2)
        sch_ui.rule("=" * 78)

        if submitted:
            steps = ["desmond-status {}".format(row["system"]) for row in submitted]
            steps.append("desmond-results --no-pse")
            if failed:
                sch_ui.next_steps("failed", steps)
            else:
                sch_ui.next_steps("ok", steps)
        elif not plan["selected"]:
            if args.gb_cutoff is None:
                sch_ui.next_steps("ok", ["Check the skipped reasons and run --dry-run again"])
            else:
                sch_ui.next_steps("ok", ["Adjust --gb-cutoff and run --dry-run again"])
        return 0 if failed == 0 else 1
    finally:
        try:
            fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
        except OSError:
            pass
        lock_handle.close()


if __name__ == "__main__":
    sys.exit(main())