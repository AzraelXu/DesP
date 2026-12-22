#!/usr/bin/env python3
"""Check, publish, or invalidate a generated contact-diagram pair."""
from __future__ import print_function

import argparse
import os
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(SCRIPT_DIR), "scripts", "lib"))

import contacts  # noqa: E402


def validate_png(path):
    try:
        from PIL import Image
    except ImportError:
        return "Pillow is required to validate the rendered PNG"
    try:
        with Image.open(path) as image:
            image.verify()
        with Image.open(path) as image:
            image.load()
            width, height = image.size
            if width < 100 or height < 100:
                return "PNG is too small ({}x{})".format(width, height)
            rgb = image.convert("RGB")
            colors = rgb.getcolors(maxcolors=1000000)
            if colors is not None and len(colors) <= 1:
                return "PNG contains no visible content"
    except Exception as exc:
        return "PNG cannot be decoded: {}".format(exc)
    return ""


def validate_svg(path):
    if not contacts.is_svg(path):
        return "SVG is not a readable drawing"
    # A diagram without any text or substantial vector content is almost
    # always the result of a missing font/rendering dependency.
    try:
        import xml.etree.ElementTree as ET
        root = ET.parse(path).getroot()
    except Exception as exc:
        return "SVG cannot be parsed: {}".format(exc)
    texts = 0
    graphics = 0
    for node in root.iter():
        name = node.tag.rsplit("}", 1)[-1]
        if name == "text" and "".join(node.itertext()).strip():
            texts += 1
        elif name in ("path", "line", "rect", "circle", "ellipse", "polygon"):
            graphics += 1
    if texts == 0 and graphics < 5:
        return "SVG contains no visible labels or interactions"
    return ""


def command_check(args):
    state, reason = contacts.validate_pair(args.project, args.system)
    if state is None:
        print(reason)
        return 1
    print("valid pair for EAF {}".format(state.get("eaf_sha256", "")[:12]))
    return 0


def command_publish(args):
    pair, reason = contacts.find_pair(args.work_dir)
    if pair is None:
        print(reason, file=sys.stderr)
        return 1
    for key in ("png", "svg"):
        problem = validate_png(pair[key]) if key == "png" else validate_svg(pair[key])
        if problem:
            print("{} {}: {}".format(key.upper(), os.path.basename(pair[key]),
                                     problem), file=sys.stderr)
            return 1
    validation = {}
    if args.validation_json:
        validation = contacts.read_json(args.validation_json)
        if not isinstance(validation, dict) or validation.get("ok") is not True \
                or not validation.get("contact_frames"):
            print("contact input validation did not confirm non-empty contacts",
                  file=sys.stderr)
            return 1
    try:
        state = contacts.publish_pair(
            args.project, args.system, args.eaf, pair,
            contacts.project_identity(args.project, args.project_id),
            validation=validation)
    except Exception as exc:
        print("cannot publish contact diagrams: {}".format(exc), file=sys.stderr)
        return 1
    print("published {} ({})".format(state["version"],
                                     state["eaf_sha256"][:12]))
    return 0


def command_fail(args):
    contacts.fail_pair(args.project, args.system, args.reason, eaf=args.eaf)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command")
    check = sub.add_parser("check")
    check.add_argument("--project", required=True)
    check.add_argument("--system", required=True)
    check.set_defaults(func=command_check)

    publish = sub.add_parser("publish")
    publish.add_argument("--project", required=True)
    publish.add_argument("--system", required=True)
    publish.add_argument("--eaf", required=True)
    publish.add_argument("--work-dir", required=True)
    publish.add_argument("--project-id", default="")
    publish.add_argument("--validation-json", default="")
    publish.set_defaults(func=command_publish)

    fail = sub.add_parser("fail")
    fail.add_argument("--project", required=True)
    fail.add_argument("--system", required=True)
    fail.add_argument("--eaf", default="")
    fail.add_argument("--reason", required=True)
    fail.set_defaults(func=command_fail)

    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help()
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())