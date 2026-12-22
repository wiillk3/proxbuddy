import Testing
@testable import ProxBuddy

/// Lines are what `flash_pm3()` in Iceman prints for each ending.
struct FlashOutcomeTests {

    @Test func successIsComplete() {
        #expect(FlashOutcome.resolve(succeeded: true, output: ["[+] All done"]) == .complete)
    }

    @Test func failedWriteStaysInBootloader() {
        let output = [
            "[!] Staying in the bootloader, rerun the flash",
            "[!] The flashing procedure failed, follow the suggested steps!",
            "[!!] Aborted on error",
        ]
        #expect(FlashOutcome.resolve(succeeded: false, output: output) == .inBootloader)
    }

    @Test func lostResetStaysInBootloader() {
        let output = ["[!] Reset not sent, short-press the button to leave flash mode"]
        #expect(FlashOutcome.resolve(succeeded: false, output: output) == .inBootloader)
    }

    @Test(arguments: ["FPGA", "BWM", "FPGA / BWM"])
    func moduleFailureLeavesTheOSRunning(module: String) {
        let output = [
            "[!] Main firmware verified, but the \(module) check or update failed",
            "[!!] Aborted on error",
        ]
        #expect(FlashOutcome.resolve(succeeded: false, output: output) == .modulesFailed)
    }

    @Test func refusedFlashWroteNothing() {
        let output = [
            "[!!] This bootloader cannot flash over a wireless link (flags 0x0000007f)",
            "[=] Nothing was written.",
        ]
        #expect(FlashOutcome.resolve(succeeded: false, output: output) == .notFlashed)
    }

    @Test @MainActor func engineRecordsCommittedLinesWithoutColors() {
        let engine = TerminalEngine()
        engine.ingestOutput("before")
        engine.startRecording()
        engine.ingestOutput("\r 512 bytes sent ( 1% )")
        engine.ingestOutput("[\u{1B}[33m!\u{1B}[0m] Staying in the bootloader, rerun the flash")
        #expect(engine.stopRecording() == ["[!] Staying in the bootloader, rerun the flash"])
        engine.ingestOutput("after")
        #expect(engine.stopRecording().isEmpty)
    }

    @Test @MainActor func cannotFlashWithoutAClient() {
        let session = PM3Session(label: "PM5 1")
        #expect(!session.canFlash)
    }
}
