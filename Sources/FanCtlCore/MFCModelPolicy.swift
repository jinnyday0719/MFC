import Foundation

public enum MFCModelPolicy {
    public static func requiresAutomaticBatteryWakeWorkaround(modelIdentifier: String) -> Bool {
        ["MacBookAir6,2", "MacBookAir7,1", "MacBookAir7,2", "MacBookPro12,1"]
            .contains(canonicalMacModelIdentifier(modelIdentifier))
    }
}
