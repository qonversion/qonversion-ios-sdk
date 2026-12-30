#!/usr/bin/env python3
"""Offline tests of storekit_lane.py: python3 .github/scripts/test_storekit_lane.py"""

import io
import json
import os
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import storekit_lane  # noqa: E402

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SOURCE = os.path.join(REPO, "Tests", "QonversionUnitTests", "StoreKitSessionTests.swift")


def results(cases):
    """xcresulttool `get test-results tests` shape: plan > bundle > suite > case."""
    return {
        "devices": [],
        "testNodes": [{
            "name": "QonversionStoreKitTests",
            "nodeType": "Test Plan",
            "result": "Passed",
            "children": [{
                "name": "QonversionStoreKitTests",
                "nodeType": "Unit test bundle",
                "children": [{
                    "name": "StoreKitSessionTests",
                    "nodeType": "Test Suite",
                    "children": [
                        {"name": name + "()", "nodeIdentifier": "StoreKitSessionTests/" + name + "()",
                         "nodeType": "Test Case", "result": verdict,
                         "children": [{"name": "iPhone", "nodeType": "Device", "result": "Passed"}]}
                        for name, verdict in cases
                    ],
                }],
            }],
        }],
    }


class DeclaredTests(unittest.TestCase):

    def test_the_real_source_declares_twelve_tests(self):
        with open(SOURCE, encoding="utf-8") as handle:
            names = storekit_lane.declared_tests(handle.read())
        self.assertEqual(len(names), 12, names)
        self.assertEqual(len(set(names)), 12)


class CheckResults(unittest.TestCase):

    EXPECTED = ["testA", "testB"]

    def test_all_passed_is_clean(self):
        self.assertEqual(storekit_lane.check_results(results([("testA", "Passed"), ("testB", "Passed")]), self.EXPECTED), [])

    def test_a_skip_fails(self):
        problems = storekit_lane.check_results(results([("testA", "Passed"), ("testB", "Skipped")]), self.EXPECTED)
        self.assertEqual(len(problems), 1)
        self.assertIn("Skipped", problems[0])

    def test_an_expected_failure_fails(self):
        problems = storekit_lane.check_results(results([("testA", "Expected Failure"), ("testB", "Passed")]), self.EXPECTED)
        self.assertEqual(len(problems), 1)

    def test_a_missing_test_fails(self):
        problems = storekit_lane.check_results(results([("testA", "Passed")]), self.EXPECTED)
        self.assertEqual(problems, ["StoreKitSessionTests.testB did not run"])

    def test_an_undeclared_test_fails(self):
        problems = storekit_lane.check_results(
            results([("testA", "Passed"), ("testB", "Passed"), ("testC", "Passed")]), self.EXPECTED)
        self.assertEqual(len(problems), 1)
        self.assertIn("testC", problems[0])

    def test_nothing_ran_fails(self):
        self.assertEqual(len(storekit_lane.check_results(results([]), self.EXPECTED)), 2)

    def test_unfamiliar_json_fails(self):
        self.assertTrue(storekit_lane.check_results({"issues": []}, self.EXPECTED))
        self.assertTrue(storekit_lane.check_results([], self.EXPECTED))

    def test_other_suites_are_ignored(self):
        payload = results([("testA", "Passed"), ("testB", "Passed")])
        payload["testNodes"][0]["children"][0]["children"].append({
            "name": "IntegrationTests", "nodeType": "Test Suite",
            "children": [{"name": "testX()", "nodeIdentifier": "IntegrationTests/testX()",
                          "nodeType": "Test Case", "result": "Skipped"}]})
        self.assertEqual(storekit_lane.check_results(payload, self.EXPECTED), [])


class PickSimulator(unittest.TestCase):

    def test_newest_ios_iphone_wins(self):
        listing = {"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [{"name": "iPhone 15", "udid": "OLD", "isAvailable": True}],
            "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [
                {"name": "iPad Pro", "udid": "IPAD", "isAvailable": True},
                {"name": "iPhone 16", "udid": "NEW", "isAvailable": True}],
            "com.apple.CoreSimulator.SimRuntime.watchOS-11-2": [{"name": "iPhone?", "udid": "WATCH"}],
        }}
        self.assertEqual(storekit_lane.pick_simulator(listing), "NEW")

    def test_ten_sorts_above_nine(self):
        listing = {"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-9-3": [{"name": "iPhone 6", "udid": "NINE"}],
            "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{"name": "iPhone 17", "udid": "TWENTYSIX"}],
        }}
        self.assertEqual(storekit_lane.pick_simulator(listing), "TWENTYSIX")

    def test_none_available(self):
        self.assertIsNone(storekit_lane.pick_simulator({"devices": {}}))


class PrepareSimulator(unittest.TestCase):

    RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-2"
    UDID = "11111111-2222-4333-8444-555555555555"

    def setUp(self):
        diagnostics = mock.patch("sys.stderr", new_callable=io.StringIO)
        diagnostics.start()
        self.addCleanup(diagnostics.stop)
        for target in ("subprocess.check_output", "subprocess.run", "time.sleep"):
            patcher = mock.patch("storekit_lane." + target)
            setattr(self, target.split(".")[-1], patcher.start())
            self.addCleanup(patcher.stop)
        environment = mock.patch.dict(os.environ, {"RUNNER_ENVIRONMENT": "self-hosted"})
        environment.start()
        self.addCleanup(environment.stop)
        self.phone = {"deviceTypeIdentifier": storekit_lane.PHONE_TYPE, "isAvailable": True, "udid": self.UDID}
        newer = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        self.other_os = json.dumps({"runtimes": [{"identifier": newer, "isAvailable": True}],
                                    "devices": {newer: [self.phone]}})

    def listing(self, devices):
        return json.dumps({"runtimes": [{"identifier": self.RUNTIME, "isAvailable": True}],
                           "devices": {self.RUNTIME: devices}})

    def test_waits_for_the_pinned_runtime_and_boots_the_existing_phone(self):
        self.check_output.side_effect = [self.other_os, self.listing([self.phone])]
        self.assertEqual(storekit_lane.prepare_simulator("26.2"), self.UDID)
        self.run.assert_called_once_with(["xcrun", "simctl", "bootstatus", self.UDID, "-b"],
                                         stdout=sys.stderr, check=True, timeout=180)

    def test_creates_a_phone_only_on_the_pinned_runtime(self):
        self.check_output.side_effect = [self.listing([dict(self.phone, isAvailable=False)]), self.UDID]
        self.assertEqual(storekit_lane.prepare_simulator("26.2"), self.UDID)
        self.assertEqual(self.check_output.call_args.args[0],
                         ["xcrun", "simctl", "create", "StoreKit iOS 26.2", storekit_lane.PHONE_TYPE, self.RUNTIME])

    def test_hosted_runner_installs_only_the_pinned_runtime_and_checks_it_again(self):
        os.environ["RUNNER_ENVIRONMENT"] = "github-hosted"
        self.check_output.side_effect = [self.other_os] * 3 + [self.listing([self.phone])]
        self.assertEqual(storekit_lane.prepare_simulator("26.2"), self.UDID)
        self.assertEqual(self.run.call_args_list[0].args[0],
                         ["xcodebuild", "-downloadPlatform", "iOS", "-buildVersion", "26.2"])
        self.assertEqual(self.run.call_args_list[1].args[0][2], "bootstatus")

    def test_never_substitutes_a_different_os_or_downloads_on_a_local_mac(self):
        self.check_output.return_value = self.other_os
        with self.assertRaises(RuntimeError):
            storekit_lane.prepare_simulator("26.2")
        self.run.assert_not_called()

    def test_failed_runtime_download_is_a_failure(self):
        os.environ["RUNNER_ENVIRONMENT"] = "github-hosted"
        self.check_output.return_value = self.other_os
        self.run.side_effect = subprocess.CalledProcessError(1, ["xcodebuild"])
        self.assertEqual(storekit_lane.main(["prepare-simulator", "--ios", "26.2"]), 1)

    def test_a_download_that_did_not_install_the_pin_cannot_pass(self):
        os.environ["RUNNER_ENVIRONMENT"] = "github-hosted"
        self.check_output.return_value = self.other_os
        self.assertEqual(storekit_lane.main(["prepare-simulator", "--ios", "26.2"]), 1)
        self.assertEqual(self.run.call_count, 1)

    def test_stalled_boot_is_a_failure(self):
        self.check_output.return_value = self.listing([self.phone])
        self.run.side_effect = subprocess.TimeoutExpired(["simctl", "bootstatus"], 180)
        self.assertEqual(storekit_lane.main(["prepare-simulator", "--ios", "26.2"]), 1)


if __name__ == "__main__":
    unittest.main()
