/// Single source of truth for the app version (read by scripts/build-app.sh).
public enum MeterVersion {
    public static let marketing = "0.2.1"
    public static let build = "3"
    /// Version of the firmware bundled in the app (Resources/firmware.bin). Must match the .bin's
    /// FW_VERSION; scripts/build-firmware.sh checks it. The app offers to flash it when the display
    /// reports an older version.
    public static let firmware = "0.3.0"
}
