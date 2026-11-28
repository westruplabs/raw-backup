import XCTest
@testable import RawBackup

final class ConfigTests: XCTestCase {
    /// A config as written by hand / by earlier versions (same as the author's own).
    let handWritten = """
    # raw-backup configuration  (~/.config/raw-backup.conf)
    JOBS='
    ~/WORK/Raw  | USB_1TB                       | Raw | mirror
    ~/WORK/Raw  | smb://peternas/USB_RAW_backup | Raw
    '

    # Read back the entire USB copy every N days (0 = never automatically).
    FULL_VERIFY_DAYS=30
    EJECT_WHEN_DONE=false
    NOTIFY=true
    NAS_UPLOAD=ask
    NAS_ASK_TIMEOUT=120
    NAS_FULL_VERIFY_DAYS=0
    NAS_VERIFY_AFTER_COPY=false
    PROGRESS_WINDOW=true
    MIRROR_MAX_DELETE_PERCENT=20
    NAS_MOUNT_TIMEOUT=90
    """

    func testParsesJobsAndSettings() {
        let c = BackupConfig.parse(handWritten)
        XCTAssertEqual(c.jobs.count, 2)
        XCTAssertEqual(c.jobs[0].source, "~/WORK/Raw")
        XCTAssertEqual(c.jobs[0].target, "USB_1TB")
        XCTAssertEqual(c.jobs[0].folder, "Raw")
        XCTAssertTrue(c.jobs[0].mirror)
        XCTAssertFalse(c.jobs[0].isNAS)
        XCTAssertTrue(c.jobs[1].isNAS)
        XCTAssertFalse(c.jobs[1].mirror)
        XCTAssertEqual(c.jobs[1].targetDisplay, "peternas/USB_RAW_backup")
        XCTAssertEqual(c.fullVerifyDays, 30)
        XCTAssertEqual(c.nasUpload, "ask")
        XCTAssertFalse(c.nasVerifyAfterCopy)
        XCTAssertEqual(c.mirrorMaxDeletePercent, 20)
        XCTAssertEqual(c.extraLines, ["NAS_MOUNT_TIMEOUT=90"])
        XCTAssertEqual(c.nasParallel, 8)
        XCTAssertEqual(BackupConfig.parse("NAS_PARALLEL=3").nasParallel, 3)
        XCTAssertNil(c.validate())
    }

    func testRoundTripKeepsEverything() {
        let c = BackupConfig.parse(handWritten)
        let again = BackupConfig.parse(c.serialize())
        XCTAssertEqual(again.jobs.map { [$0.source, $0.target, $0.folder, "\($0.mirror)"] },
                       c.jobs.map { [$0.source, $0.target, $0.folder, "\($0.mirror)"] })
        XCTAssertEqual(again.fullVerifyDays, c.fullVerifyDays)
        XCTAssertEqual(again.nasVerifyAfterCopy, c.nasVerifyAfterCopy)
        XCTAssertEqual(again.extraLines, c.extraLines)
        XCTAssertTrue(c.serialize().contains("~/WORK/Raw | USB_1TB                       | Raw | mirror"))
    }

    func testLegacySingleJobConfig() {
        let legacy = """
        SRC="$HOME/WORK/Raw"
        VOLUME_NAME="USB_1TB"
        DEST_SUBDIR="Raw"
        FULL_VERIFY_DAYS=30
        """
        let c = BackupConfig.parse(legacy)
        XCTAssertEqual(c.jobs.count, 1)
        XCTAssertEqual(c.jobs[0].source, "~/WORK/Raw")
        XCTAssertEqual(c.jobs[0].target, "USB_1TB")
        XCTAssertEqual(c.jobs[0].folder, "Raw")
        XCTAssertTrue(BackupConfig.parse(c.serialize()).jobs.count == 1)
    }

    func testValidation() {
        var c = BackupConfig()
        c.jobs = [BackupJob(source: "", target: "USB_1TB", folder: "Raw")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/a", target: "smb://nas/share/sub", folder: "x")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/a", target: "smb://nas", folder: "x")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/a", target: "/Volumes/USB", folder: "x")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/a", target: "USB", folder: "x"), BackupJob(source: "~/b", target: "USB", folder: "x")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/it's", target: "USB", folder: "x")]
        XCTAssertNotNil(c.validate())
        c.jobs = [BackupJob(source: "~/a", target: "smb://peter@nas.local/share", folder: ""),
                  BackupJob(source: "~/a", target: "USB_1TB", folder: "")]
        XCTAssertNil(c.validate())
        XCTAssertEqual(c.jobs[0].targetDisplay, "nas.local/share")
    }

    func testFormatting() {
        XCTAssertEqual(Fmt.ordinal(30), "30:e")
        XCTAssertEqual(Fmt.ordinal(1), "1:a")
        XCTAssertEqual(Fmt.ordinal(12), "12:e")
        XCTAssertEqual(Fmt.eta(-1), "Beräknar tid…")
        XCTAssertEqual(Fmt.eta(30), "under en minut kvar")
        XCTAssertEqual(Fmt.phase("Copying", isNAS: true), "Laddar upp")
        XCTAssertEqual(Fmt.requestMessage("None of the configured drives is mounted. (x)"), "Inget av dina USB-minnen är anslutet.")
    }
}
