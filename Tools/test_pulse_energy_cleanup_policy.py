"""Compile and exercise the production Foundation-only Pulse energy cleanup planner."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
POLICY = ROOT / "StrandiOS" / "Health" / "PulseEnergyCleanupPolicy.swift"
SWIFT = shutil.which("swiftc")


HARNESS = r'''import Foundation

let pulse = "dev.pulse.companion.noop"
let other = "com.example.other"

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

func sample(_ uuid: String, source: String = pulse, start: Double = 100, end: Double = 200,
            kcal: Double = 457, externalUUID: String? = nil,
            syncIdentifier: String? = nil) -> PulseEnergyCleanupRecord {
    PulseEnergyCleanupRecord(uuid: uuid, sourceBundle: source, startUnix: start, endUnix: end,
                             kcal: kcal, externalUUID: externalUUID, syncIdentifier: syncIdentifier)
}

func plan(_ records: [PulseEnergyCleanupRecord], protected: Set<String> = []) -> PulseEnergyCleanupPlan? {
    PulseEnergyCleanupPolicy.plan(records: records, protectedUUIDs: protected, sourceBundle: pulse)
}

func testAuditedDuplicateCounts() {
    var records: [PulseEnergyCleanupRecord] = []
    for index in 0..<258 {
        records.append(sample(String(format: "nov15-%04d", index), start: 1_794_745_546,
                             end: 1_794_747_203, kcal: 457.0119429052693))
    }
    for index in 0..<2_238 {
        records.append(sample(String(format: "nov06-388-%04d", index), start: 1_793_965_715,
                             end: 1_793_970_999, kcal: 388))
    }
    for index in 0..<2_238 {
        records.append(sample(String(format: "nov06-366-%04d", index), start: 1_793_971_253,
                             end: 1_793_972_702, kcal: 366))
    }
    // Condensed Nov 12 group: 1,189 copies contribute 1,188 excess records.
    for index in 0..<1_189 {
        records.append(sample(String(format: "nov12-%04d", index), start: 1_794_484_000,
                             end: 1_794_485_200, kcal: 241.5))
    }
    guard let result = plan(records) else { fatalError("audited samples should form a plan") }
    expect(result.duplicateGroupCount == 4, "the audit should produce four exact duplicate groups")
    expect(result.remove.count == 5_919, "remove only all but one sample in each audited group")
    expect(result.retained.count == 4, "retain one deterministic sample per group")
    expect(result.remove == result.remove.sorted(), "removal UUIDs must be sorted")
    expect(result.retained == result.retained.sorted(), "retained UUIDs must be sorted")
    expect(result.retained.contains("nov15-0000"), "retain the lexically first Nov 15 UUID")
    expect(result.retained.contains("nov06-388-0000"), "retain one 388 kcal UUID")
    expect(result.retained.contains("nov06-366-0000"), "retain one 366 kcal UUID")
    expect(result.retained.contains("nov12-0000"), "retain one deterministic Nov 12 UUID")
}

func testProtectedSamplesAndMultipleProtectedSamplesSurvive() {
    let oneProtected = [sample("a-protected"), sample("b-copy"), sample("c-copy")]
    guard let first = plan(oneProtected, protected: ["a-protected"]) else { fatalError("missing plan") }
    expect(first.remove == ["b-copy", "c-copy"], "only unprotected excess copies should be removed")
    expect(first.retained == ["a-protected"], "the current-workout sample must remain")

    let twoProtected = [sample("p-one"), sample("p-two"), sample("unprotected")]
    guard let second = plan(twoProtected, protected: ["p-one", "p-two"]) else { fatalError("missing plan") }
    expect(second.remove == ["unprotected"], "all protected records must remain, even when duplicated")
    expect(second.retained == ["p-one", "p-two"], "retain every protected sample")
}

func testTaggedSamplesSurviveAndUntaggedExcessIsRemoved() {
    let records = [
        sample("external-tag", externalUUID: "legacy-key"),
        sample("sync-tag", syncIdentifier: "noop:workout:100:energy"),
        sample("copy-a"),
        sample("copy-b"),
    ]
    guard let result = plan(records) else { fatalError("missing plan") }
    expect(result.remove == ["copy-a", "copy-b"], "remove only untagged excess copies")
    expect(result.retained == ["external-tag", "sync-tag"], "preserve both tagged records")
}

func testForeignSourceIsNeverRemoved() {
    let records = [sample("pulse-a"), sample("pulse-b"), sample("foreign", source: other)]
    guard let result = plan(records) else { fatalError("missing plan") }
    expect(result.remove == ["pulse-b"], "reduce only the Pulse-owned duplicate group")
    expect(result.retained.contains("foreign"), "foreign sample must remain untouched")
}

func testDuplicateMatchingUsesRawDoubleValues() {
    let start = 1_794_000_000.125
    let end = 1_794_000_060.25
    let kcal = 388.0
    let records = [
        sample("base", start: start, end: end, kcal: kcal),
        sample("start-next", start: start.nextUp, end: end, kcal: kcal),
        sample("end-next", start: start, end: end.nextUp, kcal: kcal),
        sample("kcal-next", start: start, end: end, kcal: kcal.nextUp),
    ]
    guard let result = plan(records) else { fatalError("missing plan") }
    expect(result.remove.isEmpty, "one-ULP differences must not be rounded into a duplicate")
    expect(result.duplicateGroupCount == 0, "near matches are separate exact-value groups")
    expect(result.retained.count == records.count, "all near matches must remain")
}

func testSingletonsInvalidValuesAndInvalidIntervalsAreRetained() {
    let records = [
        sample("singleton", start: 10, end: 20, kcal: 1),
        sample("nan-kcal", start: 10, end: 20, kcal: .nan),
        sample("infinite-kcal", start: 10, end: 20, kcal: .infinity),
        sample("zero-kcal", start: 10, end: 20, kcal: 0),
        sample("negative-kcal", start: 10, end: 20, kcal: -1),
        sample("nan-start", start: .nan, end: 20, kcal: 1),
        sample("infinite-end", start: 10, end: .infinity, kcal: 1),
        sample("inverted", start: 20, end: 10, kcal: 1),
    ]
    guard let result = plan(records) else { fatalError("invalid values must not invalidate the plan") }
    expect(result.remove.isEmpty, "invalid records and singletons are never cleanup candidates")
    expect(result.duplicateGroupCount == 0, "invalid values cannot form duplicate groups")
    expect(result.retained.count == records.count, "all invalid and singleton records stay retained")
}

func testOrderDoesNotChangePlan() {
    let records = [sample("c"), sample("a"), sample("b")]
    guard let forward = plan(records), let reverse = plan(Array(records.reversed())) else {
        fatalError("missing plan")
    }
    expect(forward == reverse, "input order must not affect deterministic survivors or removals")
    expect(forward.remove == ["b", "c"], "lexically first UUID is the stable survivor")
    expect(forward.retained == ["a"], "retained identifiers are stable and sorted")
}

func testDuplicateUUIDInputFailsClosed() {
    let records = [sample("same"), sample("same", source: other)]
    expect(plan(records) == nil, "duplicate UUIDs must produce no deletion plan")
    expect(plan([sample("")]) == nil, "empty UUIDs must produce no deletion plan")
}

func testRecordsAndPlanCanBePersisted() throws {
    let records = [sample("a"), sample("b")]
    let recordData = try JSONEncoder().encode(records)
    let restoredRecords = try JSONDecoder().decode([PulseEnergyCleanupRecord].self, from: recordData)
    expect(restoredRecords == records, "record backups must round-trip")
    guard let result = plan(records) else { fatalError("missing plan") }
    let planData = try JSONEncoder().encode(result)
    let restoredPlan = try JSONDecoder().decode(PulseEnergyCleanupPlan.self, from: planData)
    expect(restoredPlan == result, "the reviewed plan must round-trip")
}

testAuditedDuplicateCounts()
testProtectedSamplesAndMultipleProtectedSamplesSurvive()
testTaggedSamplesSurviveAndUntaggedExcessIsRemoved()
testForeignSourceIsNeverRemoved()
testDuplicateMatchingUsesRawDoubleValues()
testSingletonsInvalidValuesAndInvalidIntervalsAreRetained()
testOrderDoesNotChangePlan()
testDuplicateUUIDInputFailsClosed()
try testRecordsAndPlanCanBePersisted()
print("Pulse energy cleanup policy checks passed (9 scenarios)")
'''


@unittest.skipUnless(SWIFT, "swiftc is unavailable; Swift cleanup policy test skipped")
class PulseEnergyCleanupPolicyTests(unittest.TestCase):
    def test_production_cleanup_policy(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pulse-energy-cleanup-policy-") as temp_dir:
            temp = Path(temp_dir)
            module_cache = temp / "module-cache"
            module_cache.mkdir()
            harness = temp / "main.swift"
            executable = temp / "pulse-energy-cleanup-checks"
            harness.write_text(HARNESS, encoding="utf-8")
            compile_result = subprocess.run(
                [SWIFT, "-module-cache-path", str(module_cache), str(POLICY), str(harness),
                 "-o", str(executable)],
                cwd=ROOT, capture_output=True, text=True, check=False,
                env=os.environ.copy(), timeout=90,
            )
            self.assertEqual(compile_result.returncode, 0,
                             msg=f"swiftc failed:\n{compile_result.stdout}\n{compile_result.stderr}")
            run_result = subprocess.run([str(executable)], cwd=ROOT, capture_output=True,
                                        text=True, check=False, timeout=30)
            self.assertEqual(run_result.returncode, 0,
                             msg=f"cleanup checks failed:\n{run_result.stdout}\n{run_result.stderr}")
            self.assertIn("Pulse energy cleanup policy checks passed (9 scenarios)", run_result.stdout)


if __name__ == "__main__":
    unittest.main()
