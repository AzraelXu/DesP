#!/usr/bin/env python3
"""Persist PSE output names per project and expose them to collect_results."""
from __future__ import print_function

import argparse
import fcntl
import hashlib
import json
import os
import re
import shlex
import sys
import tempfile
import time
import uuid


def read_system_name(path):
    try:
        with open(path, "r") as handle:
            for line in handle:
                text = line.strip()
                if text.startswith("export "):
                    text = text[7:].strip()
                if text.startswith("SYSTEM_NAME="):
                    value = shlex.split(text.split("=", 1)[1])
                    return value[0] if value else ""
    except (IOError, OSError, ValueError):
        pass
    return ""


def load_registry(path):
    try:
        with open(path, "r") as handle:
            data = json.load(handle)
        if isinstance(data, dict) and isinstance(data.get("projects"), dict):
            return data
    except (IOError, OSError, ValueError):
        pass
    return {"schema": 1, "projects": {}}


def write_if_changed(path, data):
    text = json.dumps(data, sort_keys=True, indent=2) + "\n"
    try:
        with open(path, "r") as handle:
            if handle.read() == text:
                return
    except (IOError, OSError):
        pass
    directory = os.path.dirname(path)
    if not os.path.isdir(directory):
        os.makedirs(directory)
    fd, tmp = tempfile.mkstemp(prefix=".pse-index-", dir=directory)
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(text)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def project_id(project):
    path = os.path.join(project, "state", "project_id")
    try:
        with open(path, "r") as handle:
            value = handle.read().strip()
        if value:
            return value
    except (IOError, OSError):
        pass
    value = uuid.uuid4().hex
    try:
        directory = os.path.dirname(path)
        if not os.path.isdir(directory):
            os.makedirs(directory)
        with open(path, "w") as handle:
            handle.write(value + "\n")
        return value
    except (IOError, OSError):
        return "path-" + hashlib.sha256(os.path.realpath(project).encode("utf-8")).hexdigest()[:16]


def safe_stem(name):
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", name).strip("._") or "system"


def meta_owner(pse_path):
    try:
        with open(pse_path + ".meta", "r") as handle:
            for line in handle:
                if line.startswith("owner="):
                    return line.strip().split("=", 1)[1]
    except (IOError, OSError):
        pass
    return ""


def allocate(results_dir, projects_dir):
    registry_path = os.path.join(results_dir, ".pse-index.json")
    lock_path = os.path.join(results_dir, ".pse-index.lock")
    if not os.path.isdir(results_dir):
        os.makedirs(results_dir)
    with open(lock_path, "a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        registry = load_registry(registry_path)
        entries = registry["projects"]
        projects = []
        for name in sorted(os.listdir(projects_dir)):
            path = os.path.realpath(os.path.join(projects_dir, name))
            conf = os.path.join(path, "project.resolved.conf")
            if not os.path.isfile(conf):
                continue
            system = read_system_name(conf)
            if not system:
                continue
            projects.append({"path": path, "system": system, "id": project_id(path)})

        # Every existing filename is considered, including projects that are
        # not being collected in this invocation and projects without a PSE.
        desired_counts = {}
        for item in projects:
            if item["id"] not in entries:
                key = safe_stem(item["system"]).casefold()
                desired_counts[key] = desired_counts.get(key, 0) + 1

        used = set(entry["name"].casefold() for entry in entries.values())
        files = set()
        for name in os.listdir(results_dir):
            if name.endswith(".pse"):
                files.add(name[:-4].casefold())

        changed = False
        for item in projects:
            if item["id"] in entries:
                continue
            stem = safe_stem(item["system"])
            desired_key = stem.casefold()
            can_use = desired_key not in used and desired_counts.get(desired_key, 0) == 1
            if can_use and desired_key in files:
                owner = meta_owner(os.path.join(results_dir, stem + ".pse"))
                if owner and owner != item["id"]:
                    can_use = False
            if not can_use:
                suffix = item["id"][:8]
                candidate = "{}__{}".format(stem, suffix)
                counter = 1
                while (candidate.casefold() in used
                       or candidate.casefold() in files):
                    candidate = "{}__{}_{}".format(stem, suffix, counter)
                    counter += 1
                stem = candidate
            entries[item["id"]] = {
                "name": stem,
                "system": item["system"],
                "project": item["path"],
                "reserved_at": int(time.time()),
            }
            used.add(stem.casefold())
            changed = True

        if changed or not os.path.isfile(registry_path):
            write_if_changed(registry_path, registry)

        for item in projects:
            entry = entries[item["id"]]
            print("{}\t{}\t{}".format(item["path"], entry["name"], item["id"]))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command")
    one = sub.add_parser("allocate")
    one.add_argument("--results-dir", required=True)
    one.add_argument("--projects-dir", required=True)
    args = parser.parse_args(argv)
    if args.command != "allocate":
        return 2
    return allocate(args.results_dir, args.projects_dir)


if __name__ == "__main__":
    sys.exit(main())