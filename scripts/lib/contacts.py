#!/usr/bin/env python3
"""Store and collect protein-ligand contact diagrams.

Only a validated SVG/PNG pair is published. Project files live in immutable
version directories; symlinks point at a complete version and are replaced
atomically. Collection keeps its own copies under the work-root results tree.
"""
from __future__ import print_function

import errno
import fcntl
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

PNG_SUFFIX = "LP-Contacts_2d-Summary.png"
SVG_SUFFIX = "LP-Contacts_2d-Summary.svg"
STATE_REL = os.path.join("analysis", "contacts", "state.json")
VERSIONS_REL = os.path.join("analysis", "contacts", "versions")
VISIBLE_REL = os.path.join("results", "contacts")
LARGE_LIGAND_ATOMS = 350


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def read_json(path):
    try:
        with open(path, "r") as handle:
            return json.load(handle)
    except (IOError, OSError, ValueError):
        return None


def write_json_atomic(path, value):
    directory = os.path.dirname(path)
    if not os.path.isdir(directory):
        os.makedirs(directory)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=directory)
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(value, handle, sort_keys=True, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def is_png(path):
    try:
        with open(path, "rb") as handle:
            head = handle.read(8)
            if head != b"\x89PNG\r\n\x1a\n":
                return False
            handle.seek(max(0, os.path.getsize(path) - 12))
            tail = handle.read()
        return b"IEND" in tail
    except (IOError, OSError):
        return False


def is_svg(path):
    try:
        root = ET.parse(path).getroot()
    except (IOError, OSError, ET.ParseError):
        return False
    tag = root.tag.rsplit("}", 1)[-1]
    if tag != "svg":
        return False
    graphics = 0
    for node in root.iter():
        name = node.tag.rsplit("}", 1)[-1]
        if name in ("path", "line", "rect", "circle", "ellipse", "polygon"):
            graphics += 1
    return graphics > 0


def format_ok(name, path):
    if not os.path.isfile(path) or os.path.getsize(path) == 0:
        return False
    if name.endswith(".png"):
        return is_png(path)
    if name.endswith(".svg"):
        return is_svg(path)
    return False


def contact_result_columns(keyword):
    """Return ProtLigInter result columns that hold per-frame contact lists."""
    if keyword is None:
        return []
    return [key for key in keyword.keys()
            if str(key).endswith("Result")
            and isinstance(keyword[key], (list, tuple))]


def count_contact_frames(keyword):
    """Count frames with at least one contact in any result column."""
    frames = set()
    for key in contact_result_columns(keyword):
        for index, row in enumerate(keyword[key]):
            if isinstance(row, (list, tuple)) and len(row):
                frames.add(index)
    return len(frames)


def contact_result_error(keyword, ligand_atom_count, contact_frames):
    """Return a diagnostic for an EAF without usable contact results."""
    if contact_result_columns(keyword):
        if contact_frames:
            return ""
        return "EAF contains no protein-ligand contacts for the recorded selections"
    count = ligand_atom_count or 0
    subject = ("the {}-atom ligand".format(count) if count
               else "the selected ligand")
    hint = ("rerun analysis and check its log for "
            "'Cannot initialize ProtLigInter'")
    if count > LARGE_LIGAND_ATOMS:
        hint = ("Schrodinger skips ProtLigInter ligands with more than {} "
                "atoms; rerun analysis with the pipeline wrapper and check "
                "its log for 'Cannot initialize ProtLigInter'".format(
                    LARGE_LIGAND_ATOMS))
    return "EAF has no computed protein-ligand contact results for {}: {}".format(
        subject, hint)


def find_pair(directory):
    """Return exactly one PNG and one SVG, matched by the required suffix."""
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return None, "output directory is not readable"
    png = [n for n in names if n.endswith(PNG_SUFFIX)]
    svg = [n for n in names if n.endswith(SVG_SUFFIX)]
    if len(png) != 1 or len(svg) != 1:
        return None, "expected exactly one *{} and one *{}, found {} and {}".format(
            PNG_SUFFIX, SVG_SUFFIX, len(png), len(svg))
    return {"png": os.path.join(directory, png[0]),
            "svg": os.path.join(directory, svg[0])}, ""


def _inside(path, parent):
    try:
        return os.path.commonpath([os.path.realpath(path),
                                   os.path.realpath(parent)]) == os.path.realpath(parent)
    except ValueError:
        return False


def _state_path(project):
    return os.path.join(project, STATE_REL)


def current_eaf(project, system_name):
    return os.path.join(project, "analysis", "rmsd",
                        "{}-out.eaf".format(system_name))


def validate_pair(project, system_name=None, require_eaf=True):
    """Validate the currently published pair and its provenance.

    Returns (record, reason). The caller must still compare the EAF hash with
    the current analysis when freshness matters (collection does this).
    """
    state = read_json(_state_path(project))
    if not isinstance(state, dict):
        return None, "no contact-diagram record"
    if state.get("status") != "ok":
        return None, "last contact-diagram attempt did not succeed"
    system = system_name or state.get("system", "")
    if (not system or os.path.basename(system) != system
            or system in (".", "..")):
        return None, "contact-diagram record has no valid system name"
    if require_eaf:
        eaf = current_eaf(project, system)
        if not os.path.isfile(eaf):
            return None, "analysis EAF is missing"
        if state.get("eaf_sha256") != sha256_file(eaf):
            return None, "analysis EAF changed after the diagrams were generated"
    version = state.get("version")
    versions_root = os.path.join(project, VERSIONS_REL)
    files = state.get("files")
    if not isinstance(version, str) or not isinstance(files, list) or len(files) != 2:
        return None, "contact-diagram record is incomplete"
    version_dir = os.path.normpath(os.path.join(project, version))
    if not _inside(version_dir, versions_root):
        return None, "contact-diagram version is outside the project store"
    seen = set()
    kinds = set()
    for item in files:
        name = item.get("name", "")
        if (os.path.basename(name) != name
                or not (name.endswith(PNG_SUFFIX) or name.endswith(SVG_SUFFIX))):
            return None, "unexpected contact-diagram file name"
        if name in seen:
            return None, "duplicate contact-diagram file name"
        seen.add(name)
        kinds.add("png" if name.endswith(".png") else "svg")
        path = os.path.join(version_dir, name)
        if not format_ok(name, path):
            return None, "missing or invalid contact diagram: {}".format(name)
        if (item.get("size") != os.path.getsize(path)
                or item.get("sha256") != sha256_file(path)):
            return None, "contact diagram does not match its record: {}".format(name)
    if len(seen) != 2 or kinds != set(["png", "svg"]):
        return None, "contact-diagram pair is incomplete"
    validation = state.get("validation")
    if isinstance(validation, dict) and validation:
        if validation.get("ok") is not True or not validation.get("contact_frames"):
            return None, "contact-diagram record has no verified contacts"
    return state, ""


def _symlink_target_path(path):
    try:
        return os.readlink(path)
    except OSError:
        return None


def _unlink_owned_link(project, path):
    """Remove a publication link only when it points into this project store."""
    if not os.path.islink(path):
        return False
    resolved = os.path.realpath(path)
    if not _inside(resolved, os.path.join(project, VERSIONS_REL)):
        return False
    os.unlink(path)
    return True


def _replace_symlink(link_path, target):
    parent = os.path.dirname(link_path)
    if not os.path.isdir(parent):
        os.makedirs(parent)
    if os.path.lexists(link_path) and not os.path.islink(link_path):
        raise RuntimeError("refusing to replace non-symlink path: {}".format(link_path))
    tmp = os.path.join(parent, ".contacts-link-{}".format(os.getpid()))
    try:
        if os.path.lexists(tmp):
            os.unlink(tmp)
        os.symlink(target, tmp)
        os.replace(tmp, link_path)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)


def _files_match(directory, files):
    for item in files:
        path = os.path.join(directory, item["name"])
        if not format_ok(item["name"], path):
            return False
        if (os.path.getsize(path) != item["size"]
                or sha256_file(path) != item["sha256"]):
            return False
    return True


def publish_pair(project, system_name, eaf, pair, project_id, validation=None):
    """Publish a complete pair from a private run directory."""
    contacts_root = os.path.join(project, "analysis", "contacts")
    if not os.path.isdir(contacts_root):
        os.makedirs(contacts_root)
    digest_parts = [sha256_file(eaf)]
    files = []
    for key in ("png", "svg"):
        path = pair[key]
        name = os.path.basename(path)
        files.append({"kind": key, "name": name, "size": os.path.getsize(path),
                      "sha256": sha256_file(path)})
        digest_parts.append(files[-1]["sha256"])
    version_id = hashlib.sha256(":".join(digest_parts).encode("ascii")).hexdigest()[:20]
    version_rel = os.path.join(VERSIONS_REL, version_id)
    version_dir = os.path.join(project, version_rel)
    versions_parent = os.path.dirname(version_dir)
    if not os.path.isdir(versions_parent):
        os.makedirs(versions_parent)
    if os.path.isdir(version_dir) and not _files_match(version_dir, files):
        version_rel = os.path.join(VERSIONS_REL,
                                   "{}.repair.{}".format(version_id, os.getpid()))
        version_dir = os.path.join(project, version_rel)
    if not os.path.isdir(version_dir):
        tmp = tempfile.mkdtemp(prefix=".publish-",
                               dir=os.path.join(project, "analysis", "contacts"))
        try:
            for item in files:
                shutil.copyfile(pair[item["kind"]], os.path.join(tmp, item["name"]))
            if os.path.isdir(version_dir):
                shutil.rmtree(tmp)
            else:
                os.rename(tmp, version_dir)
        except OSError as exc:
            if exc.errno != errno.EEXIST:
                shutil.rmtree(tmp, ignore_errors=True)
                raise
            shutil.rmtree(tmp, ignore_errors=True)
    if not _files_match(version_dir, files):
        raise RuntimeError("published files failed validation")
    visible = os.path.join(project, VISIBLE_REL)
    target = os.path.relpath(version_dir, os.path.dirname(visible))
    state = {
        "schema": 1,
        "status": "ok",
        "system": system_name,
        "project_id": project_id,
        "eaf": current_eaf(project, system_name),
        "eaf_sha256": digest_parts[0],
        "version": version_rel,
        "files": files,
        "validation": validation or {},
        "updated": int(time.time()),
    }
    write_json_atomic(_state_path(project), state)
    try:
        _replace_symlink(visible, target)
    except Exception:
        fail_pair(project, system_name, "could not update project result link")
        raise
    return state


def fail_pair(project, system_name, reason, eaf=None):
    """Record a failed attempt and withdraw any pair for a different EAF."""
    old = read_json(_state_path(project)) or {}
    eaf_hash = ""
    if eaf and os.path.isfile(eaf):
        eaf_hash = sha256_file(eaf)
    state = {
        "schema": 1,
        "status": "failed",
        "system": system_name or old.get("system", ""),
        "project_id": old.get("project_id", ""),
        "eaf": eaf or old.get("eaf", ""),
        "eaf_sha256": eaf_hash,
        "reason": reason,
        "updated": int(time.time()),
    }
    visible = os.path.join(project, VISIBLE_REL)
    _unlink_owned_link(project, visible)
    write_json_atomic(_state_path(project), state)
    return state


def _read_jobs(project):
    values = {}
    path = os.path.join(project, "state", "jobs.env")
    try:
        with open(path, "r") as handle:
            for line in handle:
                text = line.strip()
                if not text or text.startswith("#") or "=" not in text:
                    continue
                key, value = text.split("=", 1)
                values[key.strip()] = value.strip().strip("'\"")
    except (IOError, OSError):
        pass
    return values


def _contacts_job_state(project):
    job = _read_jobs(project).get("CONTACTS_JOB", "")
    if not job:
        return "", ""
    qstat = os.environ.get("QSTAT") or "qstat"
    if not shutil.which(qstat):
        return job, "submitted"
    try:
        proc = subprocess.Popen([qstat, "-f", job], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
        out, _err = proc.communicate()
    except OSError:
        return job, "submitted"
    states = set()
    for line in out.decode("utf-8", "replace").splitlines():
        if "job_state" in line and "=" in line:
            states.add(line.split("=", 1)[1].strip().upper())
    if states & set(["Q", "R", "H", "E"]):
        return job, "active"
    if "C" in states:
        return job, "completed"
    return job, "submitted"


def diagnose(project, system_name):
    """Explain why a contact pair is absent or unusable."""
    eaf = current_eaf(project, system_name)
    if not os.path.isfile(eaf):
        return "no usable analysis EAF; rerun analysis before requesting contact diagrams"
    job, job_state = _contacts_job_state(project)
    state = read_json(_state_path(project))
    if job_state == "active":
        return "contact-diagram job {} is queued or running; no result collected yet".format(job)
    if not isinstance(state, dict):
        if job:
            return "contact-diagram job {} ended without a valid result".format(job)
        return _backfill_message(project, "contact diagrams were never generated")
    if state.get("status") == "failed":
        reason = state.get("reason") or "generation failed"
        return _backfill_message(project, "contact-diagram generation failed: {}".format(reason))
    if state.get("status") == "ok":
        if state.get("eaf_sha256") != sha256_file(eaf):
            return _backfill_message(
                project, "analysis EAF changed after the diagrams were generated")
        return "published contact-diagram files are missing or invalid"
    return _backfill_message(project, "contact diagrams are not available")


def _backfill_message(project, reason):
    snapshot = os.path.join(project, "system.conf.snapshot")
    if os.path.isfile(snapshot):
        return "{}; backfill only this stage with: desmond-submit {} --from contacts".format(
            reason, snapshot)
    return reason


def project_identity(project, value=None):
    path = os.path.join(project, "state", "project_id")
    try:
        with open(path, "r") as handle:
            stored = handle.read().strip()
        if stored:
            return stored
    except (IOError, OSError):
        pass
    if value:
        return value
    return os.path.realpath(project)


def _owner_key(system_name):
    return system_name


def _load_ownership(store):
    data = read_json(os.path.join(store, "ownership.json"))
    return data if isinstance(data, dict) else {}


def _write_ownership(store, data):
    write_json_atomic(os.path.join(store, "ownership.json"), data)


def _remove_total_link(store, target):
    if not os.path.islink(target):
        return False
    resolved = os.path.realpath(target)
    if not _inside(resolved, os.path.join(store, "versions")):
        return False
    os.unlink(target)
    return True


def sync_results(root, projects):
    """Copy verified project pairs into <root>/results/contacts.

    Every failure is reported as a warning and contained to that project.
    Returns the number of systems whose visible result is current.
    """
    results_dir = os.path.join(root, "results")
    store = os.path.join(results_dir, ".contacts-store")
    visible_root = os.path.join(results_dir, "contacts")
    versions_root = os.path.join(store, "versions")
    for path in (store, versions_root, visible_root):
        if not os.path.isdir(path):
            os.makedirs(path)
    lock_path = os.path.join(store, "lock")
    with open(lock_path, "a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        ownership = _load_ownership(store)
        valid_count = 0
        for project in projects:
            if not os.path.isdir(project):
                continue
            try:
                valid_count += _sync_one(root, results_dir, store, visible_root,
                                         ownership, project)
            except Exception as exc:
                print("WARN: contacts for {} not collected: {}".format(
                    project, exc), file=sys.stderr)
        _write_ownership(store, ownership)
    return valid_count


def _sync_one(root, results_dir, store, visible_root, ownership, project):
    state = read_json(_state_path(project))
    system = ""
    if isinstance(state, dict):
        system = state.get("system", "")
    if not system:
        # A project without contact output still needs a useful name.
        system = os.path.basename(os.path.normpath(project))
    owner_id = project_identity(project)
    key = _owner_key(system)
    target = os.path.join(visible_root, system)

    def warn(message):
        print("WARN: contacts {}: {}".format(system, message), file=sys.stderr)

    def withdraw_owned(reason):
        entry = ownership.get(key)
        if entry and entry.get("project_id") == owner_id:
            if _remove_total_link(store, target):
                warn("{}; removed the previously collected pair".format(reason))
            elif os.path.islink(target) or os.path.exists(target):
                warn("{}; existing result is not managed by the pipeline".format(reason))
            else:
                warn(reason)
        else:
            if os.path.islink(target) or os.path.exists(target):
                warn("{}; existing result belongs to another project".format(reason))
            else:
                warn(reason)
        return 0

    record, reason = validate_pair(project, system, require_eaf=True)
    if record is None:
        return withdraw_owned(diagnose(project, system))
    project_id = record.get("project_id") or owner_id
    if project_id != owner_id:
        return withdraw_owned("contact record belongs to a different project")

    entry = ownership.get(key)
    if entry and entry.get("project_id") not in (None, "", project_id):
        warn("system name is already owned by {}; leaving it unchanged".format(
            entry.get("project", "another project")))
        return 0
    if not entry and (os.path.lexists(target)):
        warn("result path already exists and is not managed by the pipeline")
        return 0

    version_rel = record["version"]
    version_dir = os.path.join(project, version_rel)
    version_id = os.path.basename(os.path.normpath(version_dir))
    dest_dir = os.path.join(store, "versions", system, version_id)
    desired = sorted(item["name"] for item in record["files"])
    current_ok = False
    if os.path.islink(target):
        try:
            current_ok = (os.path.realpath(target) == os.path.realpath(dest_dir)
                          and sorted(os.listdir(dest_dir)) == desired
                          and _files_match(dest_dir, record["files"]))
        except OSError:
            current_ok = False
    if not current_ok:
        if os.path.isdir(dest_dir) and not _files_match(dest_dir, record["files"]):
            dest_dir = "{}.repair.{}".format(dest_dir, os.getpid())
        if not os.path.isdir(dest_dir):
            parent = os.path.dirname(dest_dir)
            if not os.path.isdir(parent):
                os.makedirs(parent)
            tmp = tempfile.mkdtemp(prefix=".copy-", dir=parent)
            try:
                for item in record["files"]:
                    src = os.path.join(version_dir, item["name"])
                    dst = os.path.join(tmp, item["name"])
                    shutil.copyfile(src, dst)
                    if sha256_file(dst) != item["sha256"]:
                        raise RuntimeError("copy changed while collecting: {}".format(src))
                try:
                    os.rename(tmp, dest_dir)
                except OSError as exc:
                    if exc.errno != errno.EEXIST:
                        raise
                    shutil.rmtree(tmp, ignore_errors=True)
            finally:
                if os.path.isdir(tmp):
                    shutil.rmtree(tmp, ignore_errors=True)
        link_target = os.path.relpath(dest_dir, os.path.dirname(target))
        _replace_symlink(target, link_target)
    ownership[key] = {"project_id": project_id, "project": os.path.realpath(project)}
    return 1

