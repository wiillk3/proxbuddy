import Foundation

/// How far `pm3_flash()` got. It runs the same steps as `pm3-flash-all`
/// (bootrom, OS, then FPGA and BWM), and its status code does not say which
/// one failed. That matters: a half-written OS leaves the device waiting in
/// the bootloader, while a failed FPGA or BWM step leaves it running normally.
enum FlashOutcome: Equatable {
    case complete
    /// The device is in the bootloader and takes another flash right away.
    case inBootloader
    /// Bootrom / OS are written and verified, the FPGA or BWM step failed.
    case modulesFailed
    /// Stopped before the images were written.
    case notFlashed

    /// `output` is the client's flash output with ANSI codes stripped. The
    /// phrases are from `flash_pm3()` / `flash_stop_flashing()` in Iceman.
    static func resolve(succeeded: Bool, output: [String]) -> FlashOutcome {
        if succeeded { return .complete }
        if output.contains(where: { $0.contains("Main firmware verified, but") }) {
            return .modulesFailed
        }
        if output.contains(where: {
            $0.contains("Staying in the bootloader") || $0.contains("Reset not sent")
        }) {
            return .inBootloader
        }
        return .notFlashed
    }

    var message: String {
        switch self {
        case .complete:
            return "[+] update finished — reconnecting client"
        case .inBootloader:
            return "[!] the device is waiting in the bootloader. Keep it powered, don't press its button, and run the update again from Device Info."
        case .modulesFailed:
            return "[!] bootrom / OS are fine, but the FPGA or BWM update did not finish. Run the update again to retry it."
        case .notFlashed:
            return "[!] update stopped before the firmware was written — see the messages above."
        }
    }
}
