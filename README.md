# raw-backup

Verified, incremental backup of folders to USB drives – and optionally a NAS – on macOS. Plug in a drive and the backup starts by itself; every copied file is checked with SHA-256 against the original. Think of it as a small, free alternative to ChronoSync's "copy + verify" for external drives.

## Raw Backup app (menu bar)

A small Mac app (Swedish interface, macOS 13 or later) on top of the script:

- **Menu bar icon** showing status, live progress (percentage in the menu bar), the result of the last run and uploads that are not checked yet.
- **Buttons** to run the backup, upload to the NAS, do a dry run, full checks of USB drives or the NAS, stop a running backup and open the log.
- **Settings window** – add jobs with a folder picker, choose USB drive or NAS, turn on mirroring, and set every option without editing the config file.
- **Progress window** that opens when there is something to copy, and offers to check new NAS uploads when it is done.
- **Keeps itself set up** – installs and updates `raw-backup.sh` and its background services. The automatic backup still runs when a drive is plugged in, even when the app is not open.

Install or update (no Apple developer signature, so install it from Terminal to avoid Gatekeeper warnings):

```bash
curl -fsSL https://github.com/westruplabs/raw-backup/releases/latest/download/Raw-Backup.zip -o /tmp/Raw-Backup.zip && ditto -x -k /tmp/Raw-Backup.zip /Applications && open "/Applications/Raw Backup.app"
```

The app is built and tested on GitHub (`app/`, `.github/workflows/build-app.yml`); each build is published under [Releases](https://github.com/westruplabs/raw-backup/releases). It uses the same config file as the script, so you can switch between the app and the command line. Runs started from the app go through a second LaunchAgent (`se.westruplabs.raw-backup.request`), so they have the same macOS permissions as the automatic backup.

You can also use the script on its own, without the app, as described below.

## Features

1. **Starts automatically** when a configured drive is mounted (launchd `StartOnMount`). Other drives are ignored.
2. **Multiple jobs** – back up several folders, to one or several drives. Each job is *source folder → drive → folder on the drive*.
3. **Copies only new and changed files** – compares size and modification time with the copy on the drive.
4. **Verifies every copied file** – the SHA-256 of original and copy must match, otherwise the file is copied again. Files are written under a temporary name and renamed only when complete, so pulling the drive never leaves half-written files.
5. **Keeps checksums on the drive** (`.raw-backup/jobs/<folder>/manifest.sha256`).
6. **Full check every 30 days** – reads back the entire copy and compares it with the stored checksums. Damaged files are copied again from the original.
7. **Optional NAS upload** – after the USB backup, the same folders can go to a NAS share (SMB/AFP). By default you are asked first, with the size of the upload, so you can say "Not now" on a slow connection. An unreachable NAS is skipped quietly.
8. **Progress window** – when a backup or NAS upload starts in the background, a Terminal window opens with live progress (percentage, speed, time left) and shows a summary when it is done. You can close it at any time; the backup continues. Without the window you get notifications at 25, 50 and 75 % instead (for jobs over 2 GB), and `--status` shows progress at any time.
9. **Notifications** when a backup is done or something went wrong. Log in `~/Library/Logs/raw-backup.log`.

By default the script **never deletes** anything: files you delete from a source folder stay on the drive or NAS. Mark a job `mirror` and its copy follows the source exactly instead – see [Mirror jobs](#mirror-jobs).

## Installation

```bash
git clone https://github.com/westruplabs/raw-backup.git
cd raw-backup
./install.sh
```

The installer asks for your first job (folder, drive, folder on the drive). Add more jobs later in the config file (see below).

Then, with the drive plugged in, try it without copying anything:

```bash
~/Library/Scripts/raw-backup.sh --dry-run
```

### macOS permission (important)

macOS blocks background scripts from writing to external drives until you allow it. If you get the notification *"Cannot write to …"* or the log says `Operation not permitted`:

**System Settings → Privacy & Security → Full Disk Access** → `+` → press `⌘⇧G`, type `/bin/bash` → add it and switch it on.

Then eject the drive and plug it in again. (This gives bash scripts full disk access in general – it is the standard solution for launchd scripts, but worth knowing.)

## Configuration

Everything lives in `~/.config/raw-backup.conf`. Updating the script never overwrites it.

```bash
JOBS='
~/WORK/Raw          | USB_1TB   | Raw
~/Documents/Work    | USB_1TB   | Work
~/WORK/Raw          | BACKUP_2  | Raw
'
```

One job per line: **source folder | drive name | folder on the drive**.

- **Drive name** is the name shown in Finder (the folder name under `/Volumes`).
- **Folder on the drive** can be left out – it then gets the source folder's name. Use `.` for the top level of the drive.
- Several folders can go to the same drive, and the same folder can go to several drives. When a drive is plugged in, all of its jobs run one after another.
- Lines starting with `#` are ignored.

Check your jobs and which drives are connected:

```bash
~/Library/Scripts/raw-backup.sh --list
```

### Mirror jobs

Add `mirror` as a fourth column to make the copy an exact mirror of the source: files and folders you delete from the source are deleted from the copy too, so the drive does not fill up with old work.

```bash
JOBS='
~/WORK/Raw | USB_1TB                   | Raw | mirror
~/WORK/Raw | smb://peternas/RAW_backup | Raw
'
```

Here the USB drive mirrors `Raw`, while the NAS keeps everything until you delete it yourself.

- Deletions happen **before** copying, so the space is freed for the new files.
- **Safety:** if part of the source folder cannot be read, nothing is deleted that time. If more than `MIRROR_MAX_DELETE_PERCENT` (default 20 %) of the copy would be deleted at once, you are asked first; no answer means nothing is deleted.
- `--dry-run` lists what would be deleted. Every deleted file is listed in the log.
- Folders that no longer exist in the source are removed once empty.

### NAS jobs

A NAS share is written as `smb://server/share` in the drive column:

```bash
JOBS='
~/WORK/Raw   | USB_1TB                    | Raw
~/WORK/Raw   | smb://hemmanas.local/backup | Photos/Raw
'
```

- Connect to the share once in Finder (**Go → Connect to Server**) and tick **Remember this password in my keychain**. The script mounts the share itself when needed, using the saved password, and unmounts it again afterwards. A share you have mounted yourself is used and left mounted.
- Subfolders go in the third column, not in the address.
- NAS jobs run **after** the USB jobs, so the USB drive is done (and ejected, if `EJECT_WHEN_DONE=true`) before a slow upload starts. They copy from the Mac's source folder, not from the USB drive.
- `NAS_UPLOAD` decides what happens after a USB backup:

| `NAS_UPLOAD` | |
|---|---|
| `ask` (default) | A dialog asks *"Upload 140 files (3.2 GB) to the NAS now?"*. No answer within `NAS_ASK_TIMEOUT` seconds counts as *Not now*. If nothing has changed, you are not asked. |
| `auto` | Upload without asking whenever the NAS can be reached. |
| `off` | Never automatically. Upload when it suits you with `raw-backup.sh --nas`. |

- If the NAS cannot be reached (e.g. you are away from home), it is skipped in a few seconds and you get a notification.
- If the connection drops mid-upload, the run stops and continues next time. Files already uploaded and verified are not uploaded again.
- **Fast mode:** set `NAS_VERIFY_AFTER_COPY=false` to skip reading each file back from the NAS right after uploading it. Over the internet this can almost halve the upload time. Only the file size is checked during upload; the checksum of the original is saved and the file is remembered as *unchecked*. When the upload is done, the progress window offers to check the new files – press **Y** now, or leave the window open and press Y later when you are on a better connection. You can also run `raw-backup.sh --nas --verify-new` at any time. Damaged files are uploaded again. USB drives are always checked right after copying.
- The full read-back check is off for NAS jobs by default (`NAS_FULL_VERIFY_DAYS=0`), since it downloads the whole copy. Run it yourself on a good connection: `raw-backup.sh --nas --verify-all`.
- Synology's `@eaDir` and `#recycle` folders are ignored.

Other settings:

| Setting | Default | |
|---|---|---|
| `FULL_VERIFY_DAYS` | `30` | Full check every N days per job, `0` = off |
| `EJECT_WHEN_DONE` | `false` | Eject the drive when all its jobs succeeded |
| `NOTIFY` | `true` | macOS notifications |
| `MIRROR_MAX_DELETE_PERCENT` | `20` | Mirror jobs: ask before deleting more than this share of the copy |
| `PROGRESS_WINDOW` | `true` | Open a Terminal window with live progress when there is something to copy |
| `NAS_UPLOAD` | `ask` | NAS jobs after a USB backup: `ask`, `auto` or `off` |
| `NAS_ASK_TIMEOUT` | `120` | Seconds to wait for an answer before skipping the NAS |
| `NAS_FULL_VERIFY_DAYS` | `0` | Full check of NAS copies every N days, `0` = only manually |
| `NAS_VERIFY_AFTER_COPY` | `true` | Read each file back from the NAS after upload; `false` = faster |
| `NAS_PARALLEL` | `8` | Files uploaded to the NAS at the same time – much faster for small files over the internet |

## Usage

| Command | What it does |
|---|---|
| `raw-backup.sh` | Run every job whose drive is mounted (this runs automatically) |
| `raw-backup.sh --dry-run` | Show what would be copied (and deleted, for mirror jobs) |
| `raw-backup.sh --verify-all` | Full check of the copies now, repairing damaged files |
| `raw-backup.sh --status` | Show progress of a running backup |
| `raw-backup.sh --watch` | Live progress of a running backup (what the progress window shows) |
| `raw-backup.sh --list` | Show configured jobs and whether their drives / NAS are available |
| `raw-backup.sh --nas` | Upload to the NAS now, without asking |
| `raw-backup.sh --nas --dry-run` | Show what would be uploaded to the NAS |
| `raw-backup.sh --nas --verify-new` | Check only the NAS uploads made in fast mode that are not checked yet |
| `raw-backup.sh --nas --verify-all` | Full check of the NAS copies |

The script is installed in `~/Library/Scripts/`. Run in Terminal, it shows a live progress line:

```
[Raw → USB_1TB] Copying [##########---------------]  41%  84.2 GB of 205.0 GB  96.3 MB/s  about 21 min left  (1203/2950 files)
```

## Good to know

- **Wait for the "done" notification** before pulling the drive. If you pull it mid-run, the run stops safely and continues next time.
- **With NAS jobs** you can pull the USB drive as soon as its "done" notification appears – the NAS upload reads from the Mac, not from the drive.
- **The check right after copying** may in some cases read the copy from the macOS memory cache rather than from the drive. The periodic full check runs right after the drive is plugged in and reads from the drive itself – that is the one that catches damage that happens on the drive over time.
- **The full check takes time** – roughly as long as reading the whole copy (500 GB on a cheap USB stick can take an hour or more).
- **Drives are recognised by name.** Two drives with the same name are treated as the same drive.
- **One USB drive is not a complete backup.** Drives fail and get lost. Keep at least one more copy elsewhere (NAS or cloud).
- Works with drives formatted as APFS, Mac OS Extended and exFAT. NTFS drives are read-only on macOS.
- Upgrading from the first version: an old single-folder config (`SRC`, `VOLUME_NAME`, `DEST_SUBDIR`) keeps working, and existing checksums on the drive are moved automatically.

## Uninstall

```bash
./uninstall.sh
```

## License

MIT
