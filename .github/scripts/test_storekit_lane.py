#!/usr/bin/env python3
"""Offline tests of storekit_lane.py: python3 .github/scripts/test_storekit_lane.py"""

import os
import sys
import unittest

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

    def test_the_real_source_declares_seven_tests(self):
        with open(SOURCE, encoding="utf-8") as handle:
            names = storekit_lane.declared_tests(handle.read())
        self.assertEqual(len(names), 7, names)
        self.assertEqual(len(set(names)), 7)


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


if __name__ == "__main__":
    unittest.main()
