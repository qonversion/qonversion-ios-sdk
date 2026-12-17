#!/usr/bin/env python3
"""Helpers of the app-hosted StoreKit lane (DEV-2301).

  pick-simulator   print the UDID of an available iPhone simulator on the
                   newest installed iOS runtime (reads `simctl list --json`)
  assert-results   fail unless EVERY test declared in StoreKitSessionTests.swift
                   ran and passed in the result bundle — no skip, no expected
                   failure, no missing or unknown test. Reads the JSON of
                   `xcrun xcresulttool get test-results tests`.

Fail-closed: an unreadable or unfamiliar input is a failure, never a pass.
"""

import argparse
import json
import re
import subprocess
import sys

SUITE = "StoreKitSessionTests"
TEST_DECLARATION = re.compile(r"^\s*func\s+(test[A-Za-z0-9_]+)\s*\(\s*\)", re.MULTILINE)


def declared_tests(source_text):
    """The XCTest methods a Swift source declares, in order."""
    return TEST_DECLARATION.findall(source_text)


def _iter_test_cases(nodes, suite=None):
    for node in nodes or []:
        node_type = node.get("nodeType")
        current_suite = node.get("name") if node_type == "Test Suite" else suite
        if node_type == "Test Case":
            yield current_suite, node
            # Repetitions and device runs hang below a case; the case-level
            # result is the verdict, so do not descend into them.
            continue
        yield from _iter_test_cases(node.get("children"), current_suite)


def _case_name(node):
    name = node.get("name") or ""
    if name.endswith("()"):
        name = name[:-2]
    return name


def check_results(results, expected):
    """Returns a list of problems; empty means every expected test passed."""
    problems = []
    if not isinstance(results, dict) or "testNodes" not in results:
        return ["the result JSON has no testNodes; is this `xcresulttool get test-results tests` output?"]

    outcomes = {}
    for suite, node in _iter_test_cases(results["testNodes"]):
        identifier = node.get("nodeIdentifier") or ""
        if suite != SUITE and not identifier.startswith(SUITE + "/"):
            continue
        outcomes.setdefault(_case_name(node), []).append(node.get("result"))

    for name in expected:
        verdicts = outcomes.get(name)
        if not verdicts:
            problems.append(f"{SUITE}.{name} did not run")
        elif any(verdict != "Passed" for verdict in verdicts):
            problems.append(f"{SUITE}.{name} result: {', '.join(str(v) for v in verdicts)}")

    for name in sorted(set(outcomes) - set(expected)):
        problems.append(f"{SUITE}.{name} ran but is not declared in the source")

    return problems


def pick_simulator(listing):
    """UDID of an available iPhone on the newest iOS runtime, or None."""
    def runtime_version(key):
        match = re.search(r"SimRuntime\.iOS-(\d+)-(\d+)(?:-(\d+))?$", key)
        return tuple(int(part or 0) for part in match.groups()) if match else None

    runtimes = []
    for key, devices in (listing.get("devices") or {}).items():
        version = runtime_version(key)
        if version is not None:
            runtimes.append((version, devices))

    for _, devices in sorted(runtimes, key=lambda item: item[0], reverse=True):
        for device in devices:
            if device.get("isAvailable", True) and str(device.get("name", "")).startswith("iPhone"):
                return device["udid"]
    return None


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("pick-simulator")

    check = sub.add_parser("assert-results")
    check.add_argument("--xcresult", required=True)
    check.add_argument("--source", required=True, help="StoreKitSessionTests.swift")
    check.add_argument("--expect-count", type=int, required=True,
                       help="how many tests the source must declare; guards the declaration parser")
    check.add_argument("--results-json", help="read this JSON instead of calling xcresulttool (tests)")

    args = parser.parse_args(argv)

    if args.command == "pick-simulator":
        listing = json.loads(subprocess.check_output(
            ["xcrun", "simctl", "list", "devices", "available", "--json"]))
        udid = pick_simulator(listing)
        if not udid:
            print("no available iPhone simulator on any iOS runtime", file=sys.stderr)
            return 1
        print(udid)
        return 0

    with open(args.source, encoding="utf-8") as handle:
        expected = declared_tests(handle.read())
    if len(expected) != args.expect_count:
        print(f"{args.source} declares {len(expected)} tests, the lane expects {args.expect_count}: "
              f"{', '.join(expected)}. Update --expect-count together with the tests.", file=sys.stderr)
        return 1

    if args.results_json:
        with open(args.results_json, encoding="utf-8") as handle:
            raw = handle.read()
    else:
        try:
            raw = subprocess.check_output(
                ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", args.xcresult], text=True)
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"cannot read {args.xcresult}: {error}", file=sys.stderr)
            return 1

    try:
        results = json.loads(raw)
    except ValueError as error:
        print(f"xcresulttool returned unreadable JSON: {error}", file=sys.stderr)
        return 1

    problems = check_results(results, expected)
    if problems:
        print(f"StoreKit lane FAILED ({len(problems)} problem(s)):", file=sys.stderr)
        for problem in problems:
            print("  - " + problem, file=sys.stderr)
        return 1

    print(f"StoreKit lane: all {len(expected)} {SUITE} tests ran app-hosted and passed, none skipped.")
    for name in expected:
        print(f"  passed {SUITE}.{name}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
