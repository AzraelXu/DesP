#!/usr/bin/env python3
"""Selection, repeat-id allocation, and repeat config rendering.

Used by scripts/submit_repeats.py. This module never submits jobs and never
writes files; the caller owns all filesystem changes.

A repeat reuses a round-0 project (completed, or at least with its min CMS):
  * the scientific parameters are copied from the round-0 frozen config;
  * the MD start point is the round-0 minimized CMS (read-only source);
  * the repeat gets a new SYSTEM_NAME (<compound>_r1), a new PROJECT_DIR, and
    a new velocity seed;
  * existing repeat directories are never modified; the next free rN is used.

The code is standard-library only and Python 3.6 compatible.
"""

import glob
import hashlib
import json
import math
import os
import re
import shlex
from typing import Dict, List, Optional, Tuple

import sch_ui
from system_generation import bash_quote, bash_syntax_check

PROJECT_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
REPEAT_ID_RE = re.compile(r"^r[1-9][0-9]{0,5}$")
REPEAT_SUFFIX_RE = re.compile(r"_r[0-9]+$")

GB_COLUMN = "r_psp_MMGBSA_dG_Bind"

# Scientific parameters copied verbatim from the round-0 frozen config.
# Scheduler paths (QSUB/SCHRODINGER/PBS_*), PROJECT_DIR, RUN_ID, SIGNATURE and
# MD_SEED are deliberately NOT copied: they belong to the current environment
# or must be regenerated for the repeat.
SCIENCE_VARS = (
    "FORCEFIELD", "SOLVENT", "BUFFER_SIZE", "SALT_CONC",
    "MD_TIME_NS", "MD_TEMPERATURE", "MD_TRAJ_INTERVAL_PS", "MD_CUTOFF",
    "MMGBSA_LAST_NS", "MMGBSA_STEP_SIZE",
    "MMGBSA_START_FRAME", "MMGBSA_END_FRAME",
    "PREPWIZARD_PH", "PREPWIZARD_DISULFIDES", "PREPWIZARD_FILLSIDECHAINS",
    "PREPWIZARD_FILLLOOPS", "PREPWIZARD_NOIMPREF",
    "PREPWIZARD_MINIMIZE_ADJ_H", "PREPWIZARD_LABEL_PKAS",
    "RUN_ANALYSIS", "RUN_MMGBSA",
)
REQUIRED_SCIENCE_VARS = (
    "FORCEFIELD", "SOLVENT", "BUFFER_SIZE", "SALT_CONC",
    "MD_TIME_NS", "MD_TEMPERATURE", "MD_TRAJ_INTERVAL_PS", "MD_CUTOFF",
    "MMGBSA_LAST_NS", "MMGBSA_STEP_SIZE",
)
# Optional PrepWizard controls copied to repeats only when present in the
# round-0 frozen config. QA policy settings do not affect the scientific
# signature, but are copied so a repeat reuses the same validation policy.
OPTIONAL_SCIENCE_VARS = (
    "PREPWIZARD_EPIK_PH", "PREPWIZARD_FORCE_STATES",
)
OPTIONAL_QA_VARS = (
    "PREPWIZARD_PROPKA_FAIL_ACTION", "PREPWIZARD_METAL_QA_ACTION",
    "PREPWIZARD_METAL_ELEMENTS", "PREPWIZARD_METAL_N_CUTOFF",
    "PREPWIZARD_METAL_H_CUTOFF",
)
OPTIONAL_PREPWIZARD_VARS = OPTIONAL_SCIENCE_VARS + OPTIONAL_QA_VARS
NUMERIC_OVERRIDES = {
    "MD_TIME_NS", "MD_TEMPERATURE", "MD_TRAJ_INTERVAL_PS", "MD_CUTOFF",
    "BUFFER_SIZE", "SALT_CONC", "MMGBSA_LAST_NS", "MMGBSA_STEP_SIZE",
    "PREPWIZARD_PH",
}
FRAME_OVERRIDES = {"MMGBSA_START_FRAME", "MMGBSA_END_FRAME"}

FROZEN_KEYS = (
    "SYSTEM_NAME", "PROJECT_DIR", "INPUT_STRUCTURE", "PREPARED_STRUCTURE",
    "RECEPTOR_ASL", "LIGAND_ASL", "ALIGN_ASL", "MD_SEED", "SIGNATURE",
    "REPEAT_ID", "REPEAT_OF", "REPEAT_START_FROM",
) + SCIENCE_VARS + OPTIONAL_PREPWIZARD_VARS


class SelectionError(Exception):
    """A fatal, user-facing selection/configuration error."""


def read_frozen_vars(path: str, names) -> Tuple[Dict[str, str], Optional[str]]:
    """Read ``export VAR=value`` lines without executing the file.

    ``comments=False`` is important: an ASL or path may legitimately contain
    ``#`` and must not be truncated.
    """
    values = {name: "" for name in names}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                text = line.strip()
                if not text or text.startswith("#"):
                    continue
                if text.startswith("export "):
                    text = text[len("export "):].strip()
                if "=" not in text:
                    continue
                key, raw = text.split("=", 1)
                key = key.strip()
                if key not in names:
                    continue
                try:
                    parts = shlex.split(raw, comments=False)
                except ValueError as exc:
                    return values, "cannot parse {}: {}".format(key, exc)
                if not parts:
                    values[key] = ""
                else:
                    values[key] = " ".join(parts)
    except OSError as exc:
        return values, "cannot read frozen config: {}".format(exc)
    return values, None


def file_sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _finite_number(value) -> Optional[float]:
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(number):
        return None
    return number


def _stats_from_values(values: List[float]) -> Dict[str, float]:
    n = len(values)
    mean = sum(values) / n
    if n > 1:
        variance = sum((v - mean) ** 2 for v in values) / (n - 1)
        std = math.sqrt(variance)
        sem = std / math.sqrt(n)
    else:
        std = 0.0
        sem = 0.0
    return {
        "mean": mean,
        "std": std,
        "sem": sem,
        "n": n,
        "min": min(values),
        "max": max(values),
    }


def _choose_gb_column(headers: List[str]) -> Optional[str]:
    if GB_COLUMN in headers:
        return GB_COLUMN
    for header in headers:
        if "MMGBSA_dG_Bind" in header and "(NS)" not in header:
            return header
    for header in headers:
        if "MMGBSA" in header and "Bind" in header and "(NS)" not in header:
            return header
    return None


def gb_stats_from_csv(csv_path: str) -> Tuple[Optional[Dict[str, float]], Optional[str]]:
    import csv

    try:
        with open(csv_path, "r", encoding="utf-8", errors="replace", newline="") as handle:
            reader = csv.DictReader(handle)
            headers = reader.fieldnames or []
            column = _choose_gb_column(headers)
            if column is None:
                return None, "no MM-GBSA binding-energy column in {}".format(csv_path)
            values = []
            for row in reader:
                raw = (row.get(column) or "").strip()
                if not raw or raw.lower() in ("nan", "n/a", "na", "none"):
                    continue
                number = _finite_number(raw)
                if number is None:
                    continue
                values.append(number)
    except OSError as exc:
        return None, "cannot read {}: {}".format(csv_path, exc)
    if not values:
        return None, "no numeric values in column {} of {}".format(column, csv_path)
    stats = _stats_from_values(values)
    stats["column"] = column
    return stats, None


def gb_stats(project_dir: str, system_name: str) -> Tuple[Optional[Dict], Optional[str]]:
    """Return mean/std/sem/n/min/max from the per-project summary or raw CSV."""
    summary = os.path.join(project_dir, "results", "mmgbsa_summary.json")
    summary_error = ""
    if os.path.isfile(summary):
        try:
            with open(summary, "r", encoding="utf-8") as handle:
                data = json.load(handle)
            mean = _finite_number(data.get("mean"))
            n_raw = data.get("n")
            try:
                n = int(n_raw)
            except (TypeError, ValueError):
                n = 0
            if mean is None or n <= 0:
                summary_error = "summary mean/n is invalid: mean={!r} n={!r}".format(
                    data.get("mean"), n_raw)
            else:
                sem = _finite_number(data.get("sem"))
                std = _finite_number(data.get("std"))
                if std is None and sem is not None:
                    std = sem * math.sqrt(n)
                values = {
                    "mean": mean,
                    "std": std,
                    "sem": sem if sem is not None else (std / math.sqrt(n) if std is not None else None),
                    "n": n,
                    "min": _finite_number(data.get("min")),
                    "max": _finite_number(data.get("max")),
                    "column": data.get("column", GB_COLUMN),
                    "source": "summary",
                    "source_path": summary,
                    "csv": data.get("csv", ""),
                }
                return values, None
        except (OSError, ValueError) as exc:
            summary_error = "cannot read {}: {}".format(summary, exc)

    candidates = []
    preferred = os.path.join(
        project_dir, "analysis", "mmgbsa",
        "mmgbsa_{}-prime-out.csv".format(system_name))
    if os.path.isfile(preferred):
        candidates.append(preferred)
    for pattern in ("analysis/mmgbsa/*-prime-out.csv", "analysis/mmgbsa/*.csv"):
        for path in sorted(glob.glob(os.path.join(project_dir, pattern))):
            if path not in candidates:
                candidates.append(path)
    csv_errors = []
    for csv_path in candidates:
        stats, error = gb_stats_from_csv(csv_path)
        if stats is not None:
            stats["source"] = "csv"
            stats["source_path"] = csv_path
            stats["csv"] = csv_path
            return stats, None
        csv_errors.append(error)
    detail = summary_error
    if csv_errors:
        detail = (detail + "; " if detail else "") + "; ".join(csv_errors)
    return None, detail or "no MM-GBSA summary or CSV found"


def resolve_structure_path(value: str, project_dir: str, old_project_dir: str) -> str:
    """Return an absolute path, remapping a stale round-0 PROJECT_DIR prefix.

    load_system_conf() resolves relative paths against the *system config*
    directory; repeat configs live in systems/repeats/, so the generated
    config must always carry absolute paths.
    """
    if not value:
        return ""
    if os.path.isabs(value):
        candidates = []
        old = os.path.normpath(old_project_dir) if old_project_dir else ""
        if old:
            prefix = old.rstrip("/") + "/"
            if value.startswith(prefix):
                candidates.append(os.path.join(project_dir, value[len(prefix):]))
        candidates.append(value)
        for candidate in candidates:
            if os.path.isfile(candidate):
                return os.path.abspath(candidate)
        return os.path.abspath(candidates[0])
    return os.path.abspath(os.path.join(project_dir, value))


def parse_overrides(items) -> Dict[str, str]:
    overrides = {}
    for item in items or []:
        if "=" not in item:
            raise SelectionError("--override requires KEY=VALUE: {!r}".format(item))
        key, value = item.split("=", 1)
        key = key.strip()
        value = value.strip()
        if key not in SCIENCE_VARS:
            raise SelectionError(
                "--override key is not a repeatable scientific parameter: {}".format(key))
        if "\n" in value or "\r" in value:
            raise SelectionError("--override {} contains a newline".format(key))
        if key in NUMERIC_OVERRIDES:
            number = _finite_number(value)
            if number is None or number <= 0:
                raise SelectionError(
                    "--override {} must be a positive number: {!r}".format(key, value))
        elif key in FRAME_OVERRIDES:
            if value and not re.match(r"^[0-9]+$", value):
                raise SelectionError(
                    "--override {} must be a non-negative integer or empty: {!r}".format(
                        key, value))
        elif key in ("MMGBSA_STEP_SIZE",) and not re.match(r"^[1-9][0-9]*$", value):
            raise SelectionError(
                "--override {} must be a positive integer: {!r}".format(key, value))
        else:
            if not value:
                raise SelectionError("--override {} must not be empty".format(key))
            if not re.match(r"^[A-Za-z0-9_.:+ -]+$", value):
                raise SelectionError(
                    "--override {} contains unsupported characters: {!r}".format(key, value))
        overrides[key] = value
    return overrides


def _short_reason(error: str, limit: int = 240) -> str:
    text = " ".join((error or "").split())
    if len(text) > limit:
        return text[: limit - 3] + "..."
    return text


def discover_projects(work_root: str) -> List[Dict]:
    """Return candidate round-0 projects with their frozen scientific values."""
    projects_root = os.path.join(work_root, "projects")
    if not os.path.isdir(projects_root):
        raise SelectionError("projects directory not found: {}".format(projects_root))

    candidates = []
    seen_system_names = {}
    for name in sorted(os.listdir(projects_root)):
        if name.startswith("."):
            continue
        project_dir = os.path.join(projects_root, name)
        if not os.path.isdir(project_dir):
            continue
        frozen = os.path.join(project_dir, "project.resolved.conf")
        if not os.path.isfile(frozen):
            sch_ui.debug("  skip {}: no project.resolved.conf".format(name))
            continue
        values, error = read_frozen_vars(frozen, FROZEN_KEYS)
        if error:
            sch_ui.warn("skip project {}: {}".format(name, error))
            continue
        system_name = values.get("SYSTEM_NAME", "").strip()
        if not system_name:
            sch_ui.warn("skip project {}: SYSTEM_NAME is missing".format(name))
            continue
        if not PROJECT_NAME_RE.match(system_name):
            sch_ui.warn("skip project {}: unsafe SYSTEM_NAME {!r}".format(name, system_name))
            continue
        if values.get("REPEAT_ID", ""):
            # Repeat projects are never round-0 candidates.
            continue
        if REPEAT_SUFFIX_RE.search(system_name):
            sch_ui.warn(
                "project {} is named like a repeat but has no REPEAT_ID; treating it as r0".format(
                    system_name))
        if system_name in seen_system_names:
            raise SelectionError(
                "duplicate SYSTEM_NAME {!r} in {} and {}".format(
                    system_name, seen_system_names[system_name], project_dir))
        seen_system_names[system_name] = project_dir

        missing = [key for key in REQUIRED_SCIENCE_VARS
                   if not values.get(key, "").strip()]
        if missing:
            candidates.append({
                "project_dir": project_dir,
                "dir_name": name,
                "system_name": system_name,
                "config": frozen,
                "values": values,
                "error": "incomplete frozen config: missing {}".format(", ".join(missing)),
            })
            continue

        old_project_dir = values.get("PROJECT_DIR", "")
        prepared = resolve_structure_path(
            values.get("PREPARED_STRUCTURE", ""), project_dir, old_project_dir)
        raw_input = resolve_structure_path(
            values.get("INPUT_STRUCTURE", ""), project_dir, old_project_dir)
        structure = prepared or raw_input
        structure_field = "PREPARED_STRUCTURE" if prepared else "INPUT_STRUCTURE"

        min_cms = os.path.join(
            project_dir, "desmond_min_job_{}".format(system_name),
            "desmond_min_job_{}-out.cms".format(system_name))
        candidates.append({
            "project_dir": project_dir,
            "dir_name": name,
            "system_name": system_name,
            "config": frozen,
            "values": values,
            "structure": structure,
            "structure_field": structure_field,
            "min_cms": min_cms,
            "error": "",
        })
    return candidates


def existing_seeds(work_root: str, system_name: str) -> List[str]:
    """Return MD_SEED values of round 0 and every existing repeat of a compound."""
    seeds = []
    pattern = os.path.join(work_root, "projects", "{}_r*".format(system_name))
    for project_dir in sorted(glob.glob(pattern)):
        if not os.path.isdir(project_dir):
            continue
        values, error = read_frozen_vars(
            os.path.join(project_dir, "project.resolved.conf"),
            ("MD_SEED", "REPEAT_OF", "REPEAT_ID"))
        if error:
            continue
        if values.get("REPEAT_OF", "") != system_name:
            continue
        seed = values.get("MD_SEED", "").strip()
        if seed:
            seeds.append(seed)
    r0_values, r0_error = read_frozen_vars(
        os.path.join(work_root, "projects", system_name, "project.resolved.conf"),
        ("MD_SEED",))
    if not r0_error:
        seed = r0_values.get("MD_SEED", "").strip()
        if seed:
            seeds.append(seed)
    # Preserve order while removing duplicates.
    unique = []
    for seed in seeds:
        if seed not in unique:
            unique.append(seed)
    return unique


def request_fingerprint(system_name: str, repeat_id: str, start_sha256: str,
                        overrides: Dict[str, str]) -> str:
    payload = {
        "schema": 1,
        "compound": system_name,
        "repeat_id": repeat_id,
        "start_from": "md",
        "start_sha256": start_sha256,
        "overrides": overrides,
    }
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def read_repeat_meta(project_dir: str) -> Optional[Dict]:
    path = os.path.join(project_dir, "state", "repeat.json")
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or data.get("tool") != "desmond-repeat":
        return None
    return data


def allocate_repeat(work_root: str, candidate: Dict, start_number: int,
                    policy: Optional[str], overrides: Dict[str, str],
                    start_sha256: str) -> Dict:
    """Choose the target repeat id and action for one compound.

    policy is the raw --on-existing value: None (context default), "next",
    "skip", or "error".
    """
    system_name = candidate["system_name"]
    for number in range(start_number, start_number + 100):
        repeat_id = "r{}".format(number)
        system = "{}_{}".format(system_name, repeat_id)
        target_dir = os.path.join(work_root, "projects", system)
        conf_path = os.path.join(work_root, "systems", "repeats",
                                 "{}.{}.conf".format(system_name, repeat_id))
        fingerprint = request_fingerprint(
            system_name, repeat_id, start_sha256, overrides)
        target_exists = os.path.lexists(target_dir)
        conf_exists = os.path.lexists(conf_path)
        meta = read_repeat_meta(target_dir) if target_exists else None
        repeat_owned = bool(
            meta and meta.get("repeat_id") == repeat_id
            and meta.get("system_name") == system
            and meta.get("repeat_of") == system_name)
        has_jobs = os.path.isfile(os.path.join(target_dir, "state", "jobs.env"))

        if repeat_owned and not has_jobs \
                and policy not in ("skip", "error") \
                and meta.get("request_fingerprint") == fingerprint:
            return {
                "action": "resume",
                "repeat_id": repeat_id,
                "system": system,
                "target_dir": target_dir,
                "conf": conf_path,
                "fingerprint": fingerprint,
                "meta": meta,
                "reason": "resume interrupted preparation (same fingerprint)",
            }

        if not target_exists and not conf_exists:
            return {
                "action": "create",
                "repeat_id": repeat_id,
                "system": system,
                "target_dir": target_dir,
                "conf": conf_path,
                "fingerprint": fingerprint,
                "meta": None,
                "reason": "",
            }

        kind = "repeat-owned target" if repeat_owned else "foreign path"
        detail = "{} exists: {}".format(
            kind, target_dir if target_exists else conf_path)
        if policy == "skip":
            return {
                "action": "skip",
                "repeat_id": repeat_id,
                "system": system,
                "target_dir": target_dir,
                "conf": conf_path,
                "fingerprint": fingerprint,
                "meta": meta,
                "reason": detail + " (--on-existing skip)",
            }
        if policy in (None, "error") and not repeat_owned:
            return {
                "action": "error",
                "repeat_id": repeat_id,
                "system": system,
                "target_dir": target_dir,
                "conf": conf_path,
                "fingerprint": fingerprint,
                "meta": meta,
                "reason": detail + "; rerun with --on-existing next to bump or skip to leave it",
            }
        if policy == "error":
            return {
                "action": "error",
                "repeat_id": repeat_id,
                "system": system,
                "target_dir": target_dir,
                "conf": conf_path,
                "fingerprint": fingerprint,
                "meta": meta,
                "reason": detail + " (--on-existing error)",
            }
        # policy is None with a repeat-owned target, or an explicit "next":
        # leave it untouched and try the next id.
    return {
        "action": "error",
        "reason": "no free repeat id in the next 100 slots (start r{})".format(start_number),
    }


def build_plan(work_root: str, cutoff: Optional[float], start_number: int,
               policy: Optional[str], overrides: Dict[str, str]) -> Dict:
    candidates = discover_projects(work_root)
    selected = []
    skipped = []
    excluded = []
    conflicts = []

    for candidate in candidates:
        system_name = candidate["system_name"]
        if candidate.get("error"):
            skipped.append({
                "compound": system_name,
                "reason": candidate["error"],
                "source": candidate["config"],
            })
            continue
        stats, error = gb_stats(candidate["project_dir"], system_name)
        candidate["gb"] = stats
        if cutoff is not None:
            if stats is None:
                skipped.append({
                    "compound": system_name,
                    "reason": "MM-GBSA unavailable: {}".format(_short_reason(error)),
                    "source": candidate["config"],
                })
                continue
            if stats["mean"] > cutoff:
                excluded.append({
                    "compound": system_name,
                    "mean": stats["mean"],
                    "sem": stats["sem"],
                    "n": stats["n"],
                    "source": stats["source_path"],
                })
                continue

        if not os.path.isfile(candidate["min_cms"]) \
                or os.path.getsize(candidate["min_cms"]) == 0:
            skipped.append({
                "compound": system_name,
                "reason": "round-0 minimized CMS not found: {}".format(candidate["min_cms"]),
                "source": candidate["config"],
            })
            continue
        if not candidate["structure"] or not os.path.isfile(candidate["structure"]):
            skipped.append({
                "compound": system_name,
                "reason": "round-0 input structure not found: {}".format(
                    candidate["structure"] or "(empty)"),
                "source": candidate["config"],
            })
            continue

        start_sha = file_sha256(candidate["min_cms"])
        allocation = allocate_repeat(
            work_root, candidate, start_number, policy, overrides, start_sha)
        if allocation["action"] == "error":
            conflicts.append({
                "compound": system_name,
                "reason": allocation["reason"],
            })
            continue
        if allocation["action"] == "skip":
            skipped.append({
                "compound": system_name,
                "reason": allocation["reason"],
                "source": candidate["config"],
            })
            continue
        allocation.update({
            "candidate": candidate,
            "mean": stats["mean"] if stats is not None else None,
            "sem": stats["sem"] if stats is not None else None,
            "n": stats["n"] if stats is not None else None,
            "start_sha256": start_sha,
            "seeds": existing_seeds(work_root, system_name),
        })
        selected.append(allocation)

    if cutoff is None:
        selected.sort(key=lambda item: item["candidate"]["system_name"])
    else:
        selected.sort(key=lambda item: (item["mean"], item["candidate"]["system_name"]))
    return {
        "candidates": candidates,
        "selected": selected,
        "skipped": skipped,
        "excluded": excluded,
        "conflicts": conflicts,
    }


def render_repeat_conf(work_root: str, item: Dict, overrides: Dict[str, str],
                       created_at: str) -> str:
    candidate = item["candidate"]
    values = candidate["values"]
    system_name = candidate["system_name"]
    repeat_id = item["repeat_id"]
    science = {}
    for key in SCIENCE_VARS + OPTIONAL_PREPWIZARD_VARS:
        science[key] = values.get(key, "")
    science.update(overrides)
    seeds = item.get("seeds") or []

    lines = [
        "# =============================================================================",
        "# Generated by desmond-repeat at {}.".format(created_at),
        "# Repeat {} of {}; source project: {}".format(
            repeat_id, system_name, candidate["project_dir"]),
        "# Do not edit. Re-run desmond-repeat to create a new repeat config.",
        "# =============================================================================",
        "",
        "SYSTEM_NAME={}".format(bash_quote(item["system"])),
        "PROJECT_DIR={}".format(bash_quote(item["target_dir"])),
        "REPEAT_ID={}".format(bash_quote(repeat_id)),
        "REPEAT_OF={}".format(bash_quote(system_name)),
        "REPEAT_START_FROM={}".format(bash_quote("md")),
        "REPEAT_SOURCE_PROJECT={}".format(bash_quote(candidate["project_dir"])),
        "REPEAT_SOURCE_MIN_CMS={}".format(bash_quote(candidate["min_cms"])),
        "REPEAT_SOURCE_MIN_CMS_SHA256={}".format(bash_quote(item["start_sha256"])),
        "REPEAT_SOURCE_SEED={}".format(bash_quote(values.get("MD_SEED", ""))),
        "REPEAT_SOURCE_SIGNATURE={}".format(bash_quote(values.get("SIGNATURE", ""))),
        "REPEAT_SELECTION_GB={}".format(bash_quote(
            "" if item.get("mean") is None else "{:.6f}".format(item["mean"]))),
        "REPEAT_SELECTION_CUTOFF={}".format(bash_quote(
            "" if item.get("cutoff") is None else "{:.6f}".format(item["cutoff"]))),
        "REPEAT_EXCLUDE_SEEDS={}".format(bash_quote(",".join(seeds))),
        "MD_SEED={}".format(bash_quote("")),
        "MIN_SEED={}".format(bash_quote("")),
        "FORCE_STAGES={}".format(bash_quote("")),
        "RESTART_MD={}".format(bash_quote("no")),
        "",
        "{}={}".format(candidate["structure_field"],
                       bash_quote(candidate["structure"])),
        "{}={}".format(
            "INPUT_STRUCTURE" if candidate["structure_field"] == "PREPARED_STRUCTURE"
            else "PREPARED_STRUCTURE", bash_quote("")),
        "RECEPTOR_ASL={}".format(bash_quote(values.get("RECEPTOR_ASL", ""))),
        "LIGAND_ASL={}".format(bash_quote(values.get("LIGAND_ASL", ""))),
        "ALIGN_ASL={}".format(bash_quote(values.get("ALIGN_ASL", ""))),
        "",
    ]
    for key in SCIENCE_VARS:
        lines.append("{}={}".format(key, bash_quote(science.get(key, ""))))
    for key in OPTIONAL_PREPWIZARD_VARS:
        value = science.get(key, "")
        if value and value.strip():
            lines.append("{}={}".format(key, bash_quote(value)))
    lines.append("")
    content = "\n".join(lines)
    bash_syntax_check(content, item["system"])
    return content