# OS Upgrade Automation — Project Context & Session Notes

_Last updated: 2026-12-03 (IP/local-account remoting prerequisites, authenticated session verification, per-transport diagnostics, and connection-only test mode)._

> **How to use this file**: In a new chat session, tell me to "read
> `PROJECT-NOTES.md` in OSUpgradeAutomation1 and continue" - that gives me
> full context on the architecture, decisions made, and bugs already fixed,
> without needing to re-explain everything from scratch.
>
> **Standing instruction**: this file is kept up to date after every
> significant change (new fix, new feature, new test result) - not just at
> the end of a session. If you notice it drifting out of sync with the code,
> ask me to refresh it.

## What this solution does
### Latest Changes: IP/Local-Account WinRM Diagnosis

- The reported "neither port works" condition cannot be assigned a customer
  root cause without the original transport error. Found a real script
  diagnostic defect: probe exceptions were discarded as `false`, hiding
  HTTP trust, certificate and account/endpoint failures behind a reachability
  error. A socket being open is not authenticated PowerShell access.
- Initial transport selection now checks TCP and opens/disposes a real
  `New-PSSession` using the intended identity, Negotiate when credentials are
  supplied, and the selected TLS policy. It no longer gates initial access on
  a WSMan identification request that can differ from actual endpoint access.
  The permitted HTTP/HTTPS fallback order is preserved; certificate exceptions
  remain explicit, never automatic.
- Recurring normal HTTP/HTTPS probes remain lightweight. Current-user
  Test-WSMan explicitly sets `Authentication Default` instead of unintentionally
  identifying anonymously; explicit credentials still use Negotiate.
  Structured diagnostics preserve TCP outcome, failure stage, original error
  and error ID. Boolean callers inspect Connected, not object truthiness.
  Initial per-transport budget is 30 seconds including job startup; unknown
  whole-job timeouts are not described as closed TCP ports.
- IP-address targets now require explicit `-Credential` on both the
  orchestrator and read-only readiness command, with early guidance. Local
  usernames should be qualified by the target's actual computer name
  (`SERVERB\User`), not the IP or orchestrator's name. Trusted HTTPS or an
  approved exact HTTP TrustedHosts configuration is still required under
  Windows' IP/workgroup authentication policy. An HTTPS certificate for a
  hostname is not automatically valid for an IP. No trust, firewall, UAC,
  NTLM/Basic authentication or credential-delegation policy is modified.
- Added `-TestConnectionOnly`: normal initial TCP/session verification followed
  by return before target staging/prechecks/backup/Setup and before status-mirror
  publication. Local logging remains. This verifies connection access only,
  not full readiness/admin-token validation. The readiness command preserves
  the original error with relevant guidance instead of a generic port failure.
- Added focused offline regression cases for IP credential prerequisites,
  actual-session-vs-Identify behavior, network/trust/certificate/authorization
  outcomes, fallback, resource cleanup, timeout/object handling and safe
  connection-only return. The full Windows PowerShell regression suite and
  all seven script parsing checks passed after sandbox access was enabled;
  HTTP success explicitly checks that HTTPS/5986 is never attempted.
  The earlier sandbox restriction was resolved, not bypassed. These are
  offline tests, not certification of live customer WinRM policy/connectivity.

Safe diagnostic example (complete matching package, replace target details):

```powershell
$cred = Get-Credential 'SERVERB\UpgradeAdmin'
.\ServerA-Orchestrator\Start-RemoteUpgradeOrchestrator.ps1 `
    -TargetComputer '192.0.2.10' -Credential $cred -TestConnectionOnly
```

Add `-UseSSL` only for an available approved HTTPS listener whose certificate
matches the supplied identity. The result cannot guarantee customer trust,
network, authorization or subsequent upgrade behavior.

### Previous Changes: Target Storage, Readiness, And Failure Visibility

- `-RemoteStagingPath` already supported custom staging and remains available;
  it accepts a separate local folder, including paths with spaces. Added
  `-TargetDataRoot`, which defaults persistent runtime files to `Artifacts`,
  backups to `Backup`, and status to `upgrade_status.json` beneath the chosen
  root. Existing explicit `-BackupRoot`/`-StatusJsonPath` overrides win.
  Without the new root, legacy default locations are retained.
- The complete path configuration is persisted before Setup: monitor/recovery,
  scheduled tasks, both CMD hooks, markers, inventories, status readers and
  cleanup all honor it. Hooks now propagate errors instead of always returning
  zero. The new helper routines are required as a matching companion set.
- Target paths must be absolute local drive paths. Root-level, wildcard,
  UNC/network-mapped, malformed and overlapping staging/backup/artifact
  configurations are rejected. Drive and output-write validation happens
  before long-running checks. Backups still require a non-system drive.
  Setup's own Panther/CBS logs/registry and WindowsImageBackup layout remain
  Windows-managed. Select `-IsoFolder` separately for input media on another
  drive; target-root changes do not alter Server A's own log/mirror paths.
- Resumes use the stored status/backup/artifact locations and refuse conflicting
  relocation parameters. Custom cleanup only deletes the validated artifact
  container/status file, not the storage root, backup, or staging directory.
  Missing status no longer authorizes automatic cleanup; redirected paths and
  backup overlap are refused before any deletion.
- Added `-SkipDirtyBitCheck` on Server A and B. It defaults off, records
  WARN/Skipped in reports/JSON/summary, performs no dirty-bit query or repair,
  and does not bypass other checks. The logical precheck count remains 16.
- Installed VMware Tools now produce a visible version/service/minimum warning
  and persisted `VMwareToolsVersion`/`VMwareToolsCheckStatus`. This includes
  leftover Tools on non-VMware hosts. VMware's existing minimum-version and
  running-service requirements remain blocking; an acceptable version is
  still a compatibility notice, not assurance for the target OS.
- Validated current-user AD, explicit domain, and target-qualified local
  credentials across the same WinRM/session/read/final-validation paths with
  offline mocks. Explicit credentials continue to use Negotiate; TLS, UAC,
  TrustedHosts and endpoint policy are not changed. The target checks for a
  full administrative token and reports its identity before proceeding.
  Live customer policy/network consistency still needs a representative test.
- Fixed fail-open resume-inspection handling and misleading no-changes
  messages. Failed prechecks return exit 1; task/staging/handoff exceptions
  record a terminal failure at the last phase. Controlled reboot refuses a
  failed/still-running Setup task result. Exit 2 remains monitoring timeout
  and exit 3 remains unconfirmed final validation, not proof of OS failure.
- Fixed outage-history reset after cached same-phase readings, so a later
  phase-jump explanation remembers the recorded outage. Mirror access errors
  now advise checking rights/attributes or an approved alternate Server A path;
  the script does not silently change ACLs or claim an inaccessible mirror is
  current.
- Improved SFC classification for NUL-padded native output and corrected
  timestamp parsing of current-run CBS repair evidence. DISM/SFC ordering and
  the existing confirmed-corruption blocking policy are retained; no automated
  DISM repair was introduced.
- Documented and tested the unchanged workflow ranges and exact task-count
  rounding in CODE-WALKTHROUGH.md: prechecks 0-10, backup 10-25, Downlevel25-50,
  SafeOS50-70, FirstBoot70-85, OOBE85-95, validation95, and verified terminal100.
  SafeOS has no fabricated live percentage and skipped work is labeled as
  skipped/evaluated, not as a successful backup.

Example (starts Setup after all gates/backups; use only in the approved window):

```powershell
$cred = Get-Credential 'SERVERB\UpgradeAdmin'
.\ServerA-Orchestrator\Start-RemoteUpgradeOrchestrator.ps1 `
    -TargetComputer 'SERVERB.contoso.com' -Credential $cred -UseSSL `
    -RemoteStagingPath 'E:\OSUpgrade\Staging' `
    -TargetDataRoot 'E:\OSUpgrade' -IsoFolder 'E:\ISO'
```

Only append `-SkipDirtyBitCheck` when the filesystem-health exception is
explicitly approved. The offline suite covers path precedence/negative cases,
missing D:, output-write probes, both hook commands/monitor bootstrap, cleanup
scope, VMware warnings/blockers, dirty-bit bypass, identities, controlled
restart failures, SFC parsing, outage memory, and exact progress endpoints.
These checks do not execute live upgrades, repairs, or customer connections.

### Previous Fix: October 8 Monitoring Regression

The supplied testVM1 console run completed at 16:29:16 on build 20348, with a
pre-existing activation warning. Its monitoring errors were real and must not
be dismissed as ordinary reboots:

- **Reader mutex denial:** the new live reader opened
  `Global\OSUpgradeAutomationStatus`, which could be owned by a SYSTEM
  publisher and deny the remoting user access. Readers now consume published
  JSON (with a reported registry fallback), do not load target writer code,
  and never open its mutex. Writer serialization is retained.
- **Empty/nested phase history:** Windows PowerShell 5.1 preserves the JSON
  array returned by `ConvertFrom-Json` as one pipeline object. Wrapping that
  again with `@(...)` produced `[[]]` and progressively nested history. This
  caused the blank "Confirmed Setup history" line and lost phase records.
  The shared normalizer explicitly enumerates arrays/remoting lists, rejects
  malformed records, and keeps a flat list of actual execution evidence.
  Damaged persisted history triggers a log rescan even when signatures match.
- **Sequence rewind after boot:** the log rejected sequence 54 against cached
  56 after the new OS was up. The publisher now reconciles the applied OS's
  registry counter/high-water with the existing same-run JSON before writing.
  Readers also accept a lower counter when a newer boot is confirmed, while
  rejecting earlier-boot snapshots even if those carry a larger counter.
  Unrelated run IDs remain rejected. A new kickoff clears the prior-run
  cache and returns its actual RunId for monitoring.
- **Atomic mirror replacement:** Server A and B now share the same temporary
  file/atomic-replace helper, with an explicit null backup filename and bounded
  retries for file-sharing/create races. The previous `Move-Item -Force`
  overwrite fallback is removed; errors retain the last good file and remain
  visible rather than deleting/replacing it non-atomically.
- **Unnecessary remote load:** normal monitoring prefers fresh SMB JSON.
  A missing/stale file triggers at most one WinRM status/OS-state request
  before the DCOM fallback. It no longer queries CIM boot time or Task Scheduler
  on every poll. Status-task refresh requires a stale nonterminal publication
  and is throttled to once a minute; it never relaunches Setup. Repeated
  payload-read errors stay in the log without repeating every console poll.
- **Precheck load:** status reads use `PollIntervalSeconds` (15 seconds by
  default), instead of every three spinner ticks. SMB has five seconds and
  WinRM JSON reads fifteen, including job startup. The spinner still updates.
  A probe timeout is described as an observation, not proof that the network
  disconnected or the upgrade failed.
- **Setup-log load:** growing Panther logs are not fully rescanned during
  ordinary Downlevel polling. Evidence is recovered after a boot/new-build
  observation, or during stopped-process/rollback diagnosis. Safe OS remains
  a retrospective confirmation when no Windows services can report it live.

Regression evidence: the empty-history failure was reproduced before the
fix. Added tests cover repeated serialization, legacy/remoting collections,
reader mutex denial, the 56-to-54 counter scenario, boot-aware ordering,
healthy polling without extra remote payload calls, rate-limited recovery,
and a real Windows file-sharing conflict during atomic replacement. Existing
readiness, Negotiate, warning-only profiles, and completion tests remain.
These tests do not certify customer networking or execute a live upgrade.

Retest from a fresh/restored disposable pre-upgrade VM using the complete
matching companion set. Do not replace target scripts while Setup is running.
The attached run already upgraded the target; rerunning the orchestrator there
resumes verification instead of restaging scripts. Use a new release/tag for
these fixes rather than moving rc-4.

### Previous Change: Profile Counts Are Warning-Only

- Removed the user-profile-count blocking gate, including the limit of 25.
  Successful inventory now always reports a non-blocking warning with the
  actual non-special user count:

  > Detected X user profiles on the target server. Systems with a higher number
  > of user profiles may experience increased upgrade time due to additional
  > profile migration and processing activities during setup.

- User, loaded-user, system/special, and total profile counts remain available
  in the precheck report, registry/JSON, mirror, and final inventory summary.
  The CSV is still produced and retained with the backup. Inventory/CSV errors
  remain explicit warnings, not blockers or fabricated zero counts.
- Removed the obsolete count-limit/status fields and count-gate failure/summary
  messages. `-SkipUserProfileCountCheck` is no longer needed but remains accepted
  for compatibility with existing launch commands; it logs a deprecation notice
  and does not suppress inventory or the requested warning.
- The 16-check accounting and other safety gates are unchanged, including
  orphaned-profile detection, disk health, pending reboot, and the explicit
  pending-file-rename override. Negotiate authentication and bounded final
  validation are unchanged.
- Updated regression cases assert the exact warning for 0, 24, 25, 26, and 1000
  user profiles, non-blocking inventory/CSV errors, legacy-switch compatibility,
  and continued blocking for independent safety failures.

### Previous Changes: Final Validation, Profile Limit, Rename Bypass, And Backup

- WinRM authentication follow-up: integrated the supplied text reference's
  `Authentication=Negotiate` whenever explicit credentials are supplied.
  Applied consistently to HTTP/HTTPS/certificate-bypass probes, resume and
  staging sessions, WinRM JSON reads, live status/build/final-validation
  reads, and `Test-UpgradeReadiness.ps1`. Session-based copy/kickoff inherits
  those settings. No extra public switch is required; use `-Credential $cred`.
  Without credentials, existing current-user authentication defaults are
  retained. DCOM, certificate-validation policy, and TrustedHosts are unchanged.
  Negotiate does not bypass a customer's NTLM/Kerberos policy; IP/workgroup
  connections may still require approved HTTPS or a narrowly scoped
  TrustedHosts entry. Offline tests reproduce rejection without Negotiate
  and cover both credential modes across all three WinRM transports,
  HTTP-to-HTTPS fallback, and temporary-session cleanup.

- The October 1 noise attachment identifies an unsupported `-Credential`
  parameter supplied to `Get-CimInstance` in an older orchestrator, not a
  normal delay fetching the new OS. The repository already uses authenticated
  WinRM with local queries inside the remote session. Keep this corrected
  transport path and deploy the repository version, not the old attached
  text copy.
- Once the target reports Completed/CompletedWithWarnings, Server A now shows
  one **"Validating update for a few seconds"** message. It checks immediately
  and retries with five-second delays for up to 60 seconds, configurable with
  `-FinalValidationTimeoutSeconds` (1-600), capped by the remaining overall
  monitoring budget. Successful verification prints the summary immediately.
  Retry details go to the log and status mirror instead of repeated warnings
  on the console.
- If completion remains unverified, the orchestrator prints an explicit
  error and exits **3**. The mirror's `Observer.ConnectivityMode` becomes
  `ValidationFailed`; `ObservationError`/`HealthWarning` explain the reason.
  Producer status is not rewritten to Failed merely because the observer
  cannot verify it. A genuine target rollback/failure still exits 1; overall
  monitoring timeout still exits 2. No unverified-success fallback is used.
- The October 7 >25-user-profile gate and its bypass were superseded on
  October 8 by the warning-only behavior described above. No count threshold
  or profile-count bypass is required.
- New **`-SkipPendingFileRenameCheck`** bypasses only
  `PendingFileRenameOperations`; **CBS RebootPending and Windows Update
  RebootRequired remain blocking**. Registry access failures still block.
  The queue is never deleted and detected operations remain in diagnostics.
  The switch is available on Server A, Server B, and the read-only
  `Test-UpgradeReadiness.ps1` command.
- Reboot diagnostics retain `RebootPending`, `Reasons`, and `Operations` as
  observed facts. `UpgradeBlocked` and `BlockingReasons` describe the effective
  gate after an explicit bypass. The read-only command can therefore report
  a pending queue but no remaining blocker, clearly labeled as bypassed rather
  than a clean reboot state. `PendingFileRenameCheckStatus` is exposed through
  registry/JSON, all reader channels, and the final summary. The obsolete
  profile-count gate fields were removed in the October 8 change.
- Registry backup now also saves **`HKU\.DEFAULT`** to
  `D:\UpgradeBackup\<run>\Registry\HKU_.DEFAULT.hiv` (or the corresponding
  custom backup root). It uses the same `reg.exe save`, privilege handling,
  and explicit per-hive warning policy as existing hives. The eight-task
  backup count and 16 logical prechecks remain unchanged.
- DISM/SFC investigation found only **DISM `/ScanHealth` before SFC
  `/scannow`**. `/RestoreHealth` is printed as manual remediation guidance,
  not executed after SFC. Later WIM inspection (`Get-WindowsImage`) and
  installation of the Windows Server Backup feature can use servicing, but
  are not a scripted repair. This behavior is unchanged; the exact origin of
  any external repair task requires its process/task history.

The pending-file-rename bypass is deliberate risk acceptance and must not be
enabled by default. Example after approval, from the project directory on Server A:

```powershell
.\ServerA-Orchestrator\Start-RemoteUpgradeOrchestrator.ps1 -TargetComputer ServerB `
    -SkipPendingFileRenameCheck `
    -FinalValidationTimeoutSeconds 60
```

Read-only inspection using the same narrow reboot decision:

```powershell
.\ServerA-Orchestrator\Test-UpgradeReadiness.ps1 -TargetComputer ServerB -SkipPendingFileRenameCheck
```

Offline regression remains:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-ProgressAndReadiness.ps1
```

Coverage includes warning-only profile counts, counts distinct from system
profiles, independent default-off safety bypasses, actual aggregate gate rejection for other checks,
unknown inventory/CSV errors, CBS/WU preservation, exact default-hive output
and save failure, quiet validation with and without credentials, transient
recovery, short deadlines, wrong builds/runs, missing flags, rollback, and
the exit-3 summary. These are offline tests with mocked Windows I/O, not
certification of a live upgrade. Use the complete updated companion set on
a disposable target VM before customer deployment.

### Previous Fix: Phase Evidence, Reset Recovery, Completion, And Readiness

This section supersedes historical claims below that Event 1074 proves Safe OS
or that the Downlevel MoSetup counter is a cumulative end-to-end percentage.

- The supplied September 29 Setup log reaches Downlevel 100% at 17:30:25,
  starts Safe OS at 17:31:01, First Boot work at 17:31:17, and OOBE work at
  17:32:23 (timestamps as written in the log). Log replay verified all four
  phases. The console log in the repository is dated July 19 and must not be
  treated as the same run as that September attachment.
- Workflow weighting is now prechecks 0-10, backup 10-25, Downlevel 25-50,
  Safe OS 50-70, First Boot 70-85, OOBE 85-95, and validation 95-100.
  These are workflow weights, not time estimates. `PhasePercentComplete`
  resets at phase boundaries; `StagePercentComplete` still covers the whole
  Setup stage. Downlevel 100 can no longer pin a new run at overall 95.
- `SetupPhaseHistory` records actual execution-start events from both Panther
  locations, filtered by this run's Setup launch time. Planned/queued phases
  are ignored. Unchanged files are not rescanned. Safe OS/short First Boot
  phases are printed with their original timestamps after services return,
  explicitly as recovered evidence, not live telemetry from WinPE.
- WinRM up with SMB down does **not** establish Safe OS. It can reflect service
  startup, a normal/new-OS boot, rollback, or network policy. Event 1074 also
  records only a restart request. Connectivity gaps keep the last confirmed
  phase and percentage; they never manufacture a new phase.
- On the source OS, no Setup process immediately produces an ATTENTION note.
  After ten minutes without recovery it becomes Failed with the last phase,
  boot/reset evidence, task result, and log guidance. A prior Phase 4 or
  `ExpectedDisconnect` no longer disables this check. A resumed process clears
  the timer. A genuine unreachable/WinPE interval is not automatically failed.
- Server A warns after five minutes of stale/unavailable status, even if an
  old JSON file remains readable. `-StatusStaleWarningMinutes` controls that
  warning. It reports publication age separately from successful read age in
  `Observer`, alongside `HealthWarning` and live OS evidence. Payload reads are
  bounded; the whole DCOM read is capped at eight seconds and the live WinRM
  probe at fifteen. The poll interval is additional sleep, not an exact sample rate.
- WinRM status/build/Setup-flags observations can supersede stale SMB data.
  Fresh SMB JSON is preferred after the later October 8 regression fix.
  An outdated/missing status monitor is refreshed or recreated from
  its already-staged script, without relaunching Setup. Monitor tasks have a
  ten-minute execution limit; a mutex also serializes direct hook invocations.
  Unresolved Setup state resumes monitoring even when no Setup process exists;
  it is not auto-cleaned and relaunched after a reset.
- A missing PostOOBE hook can be reconciled from the target build, clear Setup
  and OOBE flags, and absent Setup processes. Interrupted Phase 7 validation is
  retried with or without the marker. Wrong builds are Failed, not
  CompletedWithWarnings. Server A requires a fresh matching live build and
  clear flags before declaring success; repeated read failures no longer
  become success. The overall monitor deadline remains an unverified timeout,
  not proof that the upgrade itself failed.
- Full prechecks now have 16 logical steps. Disk dirty-bit validation runs
  `fsutil dirty query` on local fixed NTFS volumes (including the system
  volume); a dirty, unreadable, or unknown result blocks. Typed CIM dirty-bit
  data supports localized utility output. No disk repair, dirty-bit
  modification, or automatic remedial reboot is performed.
- `-SkipOrphanedProfileCheck` defaults off and is passed from Server A to B.
  It explicitly records WARN/Skipped and bypasses only SID-to-account
  resolution. It neither deletes profiles nor disables any other check.
- Profile inventory always runs, even with that switch: non-special user,
  special/system, total registered, and loaded-user counts from
  `Win32_UserProfile`. Counts and a duration-risk note are reported in the
  console/precheck report, registry/JSON, Server A mirror, and final summary.
  Per-profile details are saved to CSV and retained with the backup. The
  October 8 change makes counts warning-only with no threshold; unavailable
  counts are still unknown, never fabricated as zero.

Example explicit orphan-check bypass (all other checks remain enabled):

```powershell
.\ServerA-Orchestrator\Start-RemoteUpgradeOrchestrator.ps1 -TargetComputer ServerB -SkipOrphanedProfileCheck
```

Offline regression, optionally replaying a supplied Setup log:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-ProgressAndReadiness.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-ProgressAndReadiness.ps1 -SetupLogPath C:\Logs\setupact.log
```

Tests cover phase weighting/history, forced-reset grace/failure, legacy reboot
state, missing hooks, interrupted validation, wrong builds, watchdogs,
stale-SMB precedence, monitor repair without Setup relaunch, transport identity,
real local-job timeout/cleanup, dirty-bit decisions, bypass wiring, and exact
profile counts. Windows I/O is mocked except temporary test artifacts and
optional read-only log replay. This is not a live full-upgrade certification;
retest the successful-upgrade and forced-reset scenarios on a disposable VM.
Deploy the complete updated companion set, not just the Server A script.
Existing runs retain their already-published high-water percentage; the new
phase weights apply cleanly to new runs.

### Previous Fix: Precheck/Backup Display And Pending Reboot Diagnostics

- Startup follow-up: `SourceFilesPath` is now resolved in the script body,
  not in a parameter default that can see an empty `$PSScriptRoot` under
  Windows PowerShell `-File`. Existing rc2 copies can supply an explicit
  `-SourceFilesPath` pointing to their sibling `ServerB-Target` folder.
  Regression tests launch extracted parameter/initialization code through
  `powershell.exe -File`, verifying default and explicit paths without
  including logging, network calls or upgrade actions.
- The Stage 1/2 banner previously read only the SMB admin share, even when
  WinRM kickoff worked. It now falls back to a separate WinRM connection
  using the selected transport and credentials. The WinRM reader is defined
  before kickoff and reused by the later monitoring loop. Initial WinRM
  transport probing is unchanged.
- The banner shows overall and stage percentages, labels cached readings,
  and logs unavailable status instead of silently showing a spinner. These
  are completed-task counts, not estimates of DISM/SFC elapsed time. A long
  check can legitimately leave the percentage unchanged until it finishes.
- Pending reboot checks now report individual rename/delete source and
  destination paths. All-empty values are ignored; real operations and
  malformed nonempty entries still block. CBS/Windows Update gates remain.
  Registry read failures are not treated as a pass. No queue is deleted.
  The later October 7 change adds only an explicit file-rename gate bypass;
  CBS and Windows Update reboot gates remain enabled.
- `ServerA-Orchestrator/Test-UpgradeReadiness.ps1` is a read-only WinRM check
  of those reboot flags, queued operations and last boot time. It does not
  stage files, run DISM/SFC, take backups, start Setup, or reboot. It is not
  a substitute for the full upgrade prechecks. Supports `-Credential`,
  `-UseSSL`, and explicit `-SkipCertificateCheck`; HTTP is the default.

From `ServerA-Orchestrator` in the new GitHub test copy on the actual
orchestrator:

```powershell
.\Test-UpgradeReadiness.ps1 -TargetComputer testVM1
```

Let any active precheck run finish first. If blocked, complete the relevant
servicing/installer work and an approved reboot, then repeat the read-only
check before another full upgrade attempt. If entries return after reboot,
use the displayed paths to investigate the owning installer/service and its
logs; do not clear registry values to force a pass. `-SkipPatchCheckLab`
does not bypass pending reboot checks. All full-run checks still execute
before the aggregate failure gate; this change does not introduce fail-fast.

Offline regression command from the project root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Tests\Test-ProgressAndReadiness.ps1
```

Coverage: actual kickoff loop with blocked SMB, WinRM JSON, missing/invalid
status, cached readings, stage labels, SMB success; WinRM transport,
credentials, path and timeout cleanup; pending rename/delete/empty/malformed
queues, CBS/Windows Update flags and unreadable registry; read-only readiness
command. Tests use mocked I/O and parse every PowerShell script under Windows
PowerShell 5.1. They do not certify live WinRM, Setup, reboots or customer
readiness. The development workstation is not the user's test orchestrator;
the user pushes local changes to GitHub and uses a fresh versioned test copy.

### Overview
Automates and remotely monitors an in-place Windows Server OS upgrade:
- **Server A** (management machine) runs the orchestrator, which stages
  files onto Server B, kicks off the upgrade, and monitors progress through
  every reboot until completion.
- **Server B** (target server) runs the pre-checks, backup, ISO mount, and
  `setup.exe` launch, then tracks its own phase/progress locally.

## Architecture / who does what (for ServiceNow or any other remote-trigger integration)
Two executable PowerShell scripts on Server B publish status through one shared
helper. Server A never computes a replacement percentage; it reads the target
through JSON (SMB or WinRM) or registry-via-CIM/DCOM and caches the last producer snapshot
during the genuine WinPE blind window:
- **`OSUpgradeStatus.ps1`** (Server B) - the sole registry/JSON/progress
  implementation dot-sourced by both target processes. It owns SchemaVersion
  2, `RunId`, `Sequence`, weighted end-to-end progress, high-water behavior,
  freshness timestamps, a named cross-process mutex, atomic JSON replacement,
  and reboot evidence.
- **`Start-TargetUpgrade.ps1`** (Server B) - runs prechecks + backup, then
  sets Phase 1 -> 2 -> 3 as it progresses through its own steps, before ever
  launching `setup.exe`. This is the ONLY phase/percent writer that runs
  synchronously as part of the kickoff call itself.
- **`Update-UpgradeStatus.ps1`** (Server B) - the actual phase/percent
  engine for everything from Downlevel onward. Registered every minute, at
  startup, and for System Events 12/6005. It is also invoked by the Event-ID-
  1074 watcher (`OSUpgradeRebootWatcher`, restart initiation) and Setup's
  `setupcomplete.cmd`/`setuprollback.cmd` (`/PostOOBE`/`/PostRollback`
  hooks). Only Microsoft's `mosetup\Volatile\SetupProgress` can supply a live
  phase-scoped Setup percentage. Restart events record evidence, not a phase.
- **Progress contract** - Stage 1 task count maps to overall 0-10, Stage 2
  task count maps to 10-25, the four Setup phases map to 25-50/50-70/70-85/85-95,
  and validation maps to 95-100. `PercentComplete` is the compatibility alias for
  `OverallPercentComplete`; `StagePercentComplete` retains the local 0-100
  value. Missing telemetry and terminal failures retain the high-water value.
- **`Start-RemoteUpgradeOrchestrator.ps1`** (Server A) - a status reader with
  bounded status-task recovery (never a replacement percentage writer).
  Polls Server B with `-PollIntervalSeconds` sleep (default 15s) via
  fresh SMB JSON, then bounded WinRM status/build observations and CIM/DCOM
  (connectivity-only observations when no status payload is readable).
  It renders `Write-Progress`, logs
  phase transitions, and prints a final summary banner (Status/Server OS/
  Build/services-comparison result) before exiting 0 (success) / 1 (failed)
  / 2 (timeout). It atomically maintains a local JSON mirror whose top-level
  fields remain the last real target snapshot and whose `Observer` object
  describes current connectivity/cache age. **If this process is killed or
  closed, the upgrade on Server B is unaffected**; a rerun restores that local
  mirror before reconnecting. This is the process a remote initiator invokes.

## File layout
```
OSUpgradeAutomation1/
├── ServerB-Target/                      (copied to & run ON Server B)
│   ├── Start-TargetUpgrade.ps1          - prechecks, backup, ISO mount, setup.exe launch (via Scheduled Task)
│   ├── OSUpgradeStatus.ps1              - shared v2 status/progress/JSON/reboot contract
│   ├── Update-UpgradeStatus.ps1         - 1-min + boot-event phase tracker and post-upgrade validation
│   ├── Remove-UpgradeArtifacts.ps1      - retention-based cleanup (registry/JSON/scheduled tasks)
│   ├── setupcomplete.cmd                - Windows Setup /PostOOBE hook (filename is mandatory-exact)
│   ├── setuprollback.cmd                - Windows Setup /PostRollback hook (filename is mandatory-exact)
│   └── LGPO.exe                         - OPTIONAL, user-supplied (Security Compliance Toolkit) - enables portable Local GPO backup
└── ServerA-Orchestrator/
    └── Start-RemoteUpgradeOrchestrator.ps1  - stages files, kicks off upgrade (unless already in progress), monitors via Write-Progress
```

## Why phase transitions can appear to "skip" (Downlevel -> Completed with
no visible Safe OS/First Boot/OOBE in between) - and whether the logic to
track them exists anyway
Polling can miss brief phases or the complete WinPE interval. It can also read
stale producer state; a phase gap must not automatically be dismissed as a fast
VM. The September fix above distinguishes these cases:
- Event 1074 no longer asserts Phase 4. Current-run Setup execution logs
  confirm Safe OS and First Boot with original timestamps once readable.
  WinRM returning without SMB is not enough to identify either phase.
- Phase 6 (OOBE) -> Phase 7 (Completed) is the most likely to be missed
  entirely: `setupcomplete.cmd` calls `Update-UpgradeStatus.ps1` directly
  (not waiting for the one-minute schedule), which sets Phase 6, then
  IMMEDIATELY calls `Invoke-PostUpgradeValidation` in the same execution,
  which sets Phase 7 a few hundred milliseconds later - both writes happen
  faster than Server A's 15-second poll interval, so Server A's snapshot
  can easily only ever see Phase 7.
- **Recovered evidence is separate from sampled state**:
  `SetupPhaseHistory` retains actual Setup execution starts when the logs
  provide them. `OSUpgradeProgress.log` records the monitor's observations,
  not a guaranteed gap-free timeline inside WinPE. Missing log evidence is
  reported honestly instead of generating fictional transitions.
- **Overall percentage IS tracked spanning all phases** (not per-phase
  only): `PercentComplete` in the registry/JSON is a single 0-100 value
  that advances monotonically across the whole run: prechecks 0-10, backup
  10-25, Setup 25-95, and validation 95-100. SafeOS or missing telemetry
  carries the last verified value and timestamp. Rollback/failure also keeps
  that high-water value rather than resetting to zero. `Set-Phase -Phase 99
  -PhaseName "Rolled Back"` is written with `Notes` describing why (including
  the SetupDiag path when present), so "failed at phase X" reporting works; the
  orchestrator's final banner (see below) now also explicitly prints "Failed
  at phase: ..." for this reason.

## New features added for change-record / ServiceNow reporting (2026-07-18)
- **Post-upgrade services comparison**: `Start-TargetUpgrade.ps1` snapshots
  every service's Name/DisplayName/Status/StartType to
  `D:\UpgradeBackup\<run>\Services_PreUpgrade.csv` before touching anything.
  `Update-UpgradeStatus.ps1`'s post-upgrade validation (Phase 7) diffs the
  live post-upgrade state against that baseline, writes a full verbose diff
  to `D:\UpgradeBackup\<run>\Services_PostUpgrade_Comparison.txt`, and sets
  `ServicesComparisonResult` = `Consistent` / `RequiresAttention` /
  `NotAvailable` (a service that was Running before and isn't after is what
  triggers `RequiresAttention`; pure StartType-only changes are recorded but
  not attention-worthy by themselves). Both the result and the report path
  travel to Server A over both status channels (file share JSON + CIM/DCOM).
- **Durable mirrored progress log**: every `Set-Phase` call in
  `Update-UpgradeStatus.ps1` now ALSO appends the same phase/percent/notes
  line to `D:\UpgradeBackup\<run>\OSUpgradeProgress.log` - a second,
  never-auto-deleted copy of the full Downlevel-to-Completed/Rolled-Back
  timeline, alongside the existing `C:\ProgramData\OSUpgradeAutomation\Logs`
  copy (which DOES get purged by `Remove-UpgradeArtifacts.ps1` after
  `-RetentionDays`).
- **Richer final summary banner** on Server A: now explicitly prints
  `OS upgrade Status: Success/Fail`, `Server OS`, `Build`, and
  `Post-upgrade services: Consistent/RequiresAttention/NotAvailable (report
  path)` before exiting - see the console-hang fix below for why it wasn't
  reliably reaching this point before.

## Registry/task cleanup - which script does what, and when
Two DIFFERENT things happen, at DIFFERENT times, and it's important not to
conflate them:
1. **Immediately** upon reaching ANY terminal state (Completed/
   CompletedWithWarnings/Failed/RolledBack), `Update-UpgradeStatus.ps1`
   itself unregisters the 3 recurring/event-driven Scheduled Tasks
   (`OSUpgradePhaseMonitor`, `OSUpgradeRebootWatcher`, `OSUpgradeSetupLaunch`)
   so they stop firing - but it does **NOT** delete the registry key, the
   JSON file, or anything under `D:\UpgradeBackup`. Status stays fully
   readable/inspectable indefinitely after completion.
2. **`-RetentionDays` days AFTER KICKOFF** (not after completion - the timer
   starts when `Start-TargetUpgrade.ps1` registers the `OSUpgradeAutoCleanup`
   task at the very start of the run), `Remove-UpgradeArtifacts.ps1` runs
   automatically and deletes: the JSON status file, the entire
   `HKLM:\SOFTWARE\OSUpgradeAutomation` registry key, and the
   `C:\ProgramData\OSUpgradeAutomation` folder (logs/markers/staged
   scripts) - it refuses to delete anything if `Status` is still
   non-terminal (safety check, override with `-Force`). **`D:\UpgradeBackup`
   is intentionally NEVER touched by this cleanup** - it's the durable
   change-record backup, not disposable monitoring metadata.
3. Can also be run manually/on-demand at any time (e.g. once a change
   ticket is verified and closed): `powershell.exe -File
   "Remove-UpgradeArtifacts.ps1" -Force`.

## Console-hang-after-Completed bug (found & fixed 2026-07-18)
After `Status=Completed`/`CompletedWithWarnings` is detected, the
orchestrator does one EXTRA independent re-check - a plain WSMan-based
`Get-CimInstance ... Win32_OperatingSystem` call from Server A - before
declaring final success, specifically to confirm the live build number
matches. That extra CIM call's failure path was **completely silent** (no
log line at all), so if it kept failing for any reason (DCOM/WMI-specific
issue distinct from plain WinRM, which was already confirmed reachable),
the console just sat at 100% Completed forever with zero visible
explanation - exactly what was observed. **Fix**: the catch block now logs
every failed attempt, and after 8 consecutive failures (~2 minutes at the
default poll interval) falls back to trusting Server B's own
already-build-verified `Status` (which itself is never set to a terminal
value until `Update-UpgradeStatus.ps1` confirms `currentBuild -eq
targetBuild` locally) rather than looping forever.

## Key design decisions
- **Dual status channel on Server B**: every phase/percent update is written
  to BOTH the registry (`HKLM:\SOFTWARE\OSUpgradeAutomation`) AND a JSON file
  (`D:\upgrade_status.json`), so Server A can read status via either the
  admin share (`\\ServerB\D$\upgrade_status.json`, no WinRM needed) or a
  DCOM-based CIM/WMI registry read (also WinRM-independent) as a fallback.
- **Server A local status mirror**: the orchestrator atomically writes
  `UpgradeStatus_<target>_Latest.json` beside its logs unless
  `-LocalStatusMirrorPath` overrides it. Real File/DCOM reads replace the
  producer snapshot. Offline/Heartbeat/poll-error updates change only the
  `Observer` object, so the last target `RunId`, `Sequence`, phase, percentage,
  and timestamps remain intact and explicitly cached through WinPE.
- **Phase model** (kept consistent across all scripts) - see "Full phase list"
  below for descriptions of each: `1` Pre-Upgrade Assessment · `2` Backup ·
  `3` Downlevel · `4` Safe OS (WinPE, blind window) · `5` First Boot ·
  `6` Second Boot/OOBE · `7` Completed · `99` Rolled Back/Failed.
- **setup.exe is launched via a Scheduled Task, not `Start-Process`**:
  `Start-TargetUpgrade.ps1` runs inside Server A's `Invoke-Command -Session`
  (WinRM) remote runspace, and a plain child process there inherits a
  restricted, non-interactive window station - Windows Setup can silently
  fail/hang when launched that way. It's instead handed off to a locally
  registered, immediately-triggered Scheduled Task (`OSUpgradeSetupLaunch`,
  SYSTEM/Highest), decoupling it from the transient WinRM token (same
  pattern SCCM/MDT use).
- **Resume detection on the orchestrator**: before staging/kicking off
  anything, `Start-RemoteUpgradeOrchestrator.ps1` reads Server B's current
  `Phase`/`Status` first. If an upgrade is already `InProgress`, it skips
  straight to the monitoring loop instead of re-staging files and
  re-invoking `Start-TargetUpgrade.ps1` (which has no re-entrancy guard of
  its own) - safe to just re-run the orchestrator after a dropped session.
- **Auto stale-attempt cleanup on Server B**: `Start-TargetUpgrade.ps1`
  itself checks for leftover state from a prior run before every new
  attempt. `Status=InProgress` alone is NOT trusted (a prior run can
  self-cancel without ever reaching a terminal status - see bug #11 below) -
  it instead looks for real activity evidence (a live `setup`/`SetupHost`/
  `SetupPrep` process, or a `setupact.log` written to within the last 5
  min - real Setup activity writes to that log every few seconds, so a
  longer gap is actually evidence of a dead attempt, not an active one).
  If genuinely active, it refuses to start a second attempt
  (`throw`). If not, it automatically unregisters the 4 scheduled tasks,
  clears the registry key, removes stale OOBE/rollback markers, and renames
  away any leftover `$WINDOWS.~BT` - then proceeds with a clean run.
- **Progress source**: live Windows Setup progress comes only from Microsoft's
  `HKLM:\SYSTEM\Setup\mosetup\Volatile\SetupProgress`. `ChildCompletion` and
  arbitrary percentages in `setupact.log` are diagnostics only and never feed
  the published number. If MoSetup is absent, the last verified value and its
  `ProgressUpdatedAtUtc` are retained with `ProgressFreshness=CarriedForward`.
- **Reboot evidence**: Event 1074 marks restart initiation. Startup and System
  Events 12/6005 trigger immediate status refreshes, but `LastBootUpTime` is
  the unique reboot identity used for `RebootCount`; Events 12 and 6005 are
  stored as corroboration and cannot double-count a boot.
- **WinRM disconnect handling on Server A**: explicit `Test-WSMan`-based
  `Mode` state machine (`ActivePolling` / `Heartbeat` / `Offline`) with clear
  transition logging ("WinRM connectivity LOST/RESTORED..."). Final success
  is only declared once `Mode -eq "ActivePolling"` again (not just ping).
- **Ping/ICMP is a best-effort signal only, never a hard gate**: some
  environments block ICMP entirely via firewall policy, in which case ping
  would NEVER succeed even though the target is fully up and
  WinRM-reachable. Both the initial pre-flight check and the main
  monitoring loop's `Get-UpgradeStatus` always attempt WinRM/file-share/
  DCOM regardless of the ping result - `Offline` is only ever reported when
  literally none of ping/WinRM/file/DCOM answer. (Fixed 2026-07-19; ping
  failure used to short-circuit everything else, including the pre-flight
  check throwing before the orchestrator could even start.)
- **WinRM transport is auto-resolved: HTTP/5985 first, then HTTPS/5986**
  (added 2026-09-09). WinRM does no protocol/port negotiation of its own -
  a cmdlet without `-UseSSL` talks 5985 and never retries over 5986 - so
  previously a target whose ONLY open listener was 5986 failed at the
  pre-flight `Test-WSMan` gate and could never be upgraded or monitored.
  Section 1b now resolves the transport ONCE up front via bounded probes
  (each wrapped in a `Start-Job`/`Wait-Job` timeout, since neither
  `Test-WSMan` nor `New-PSSession` has a native per-call timeout against a
  firewalled port), stores it in `$script:WinRMTransport`, and every WinRM
  consumer honours it: `$sessionParams` (built by `Get-WinRMSessionParams`,
  used by both `Invoke-Command` and `New-PSSession`), the monitoring loop's
  `Test-RemoteWinRM` liveness probe, and the final WSMan-based
  `Get-CimInstance` build re-confirm (which needs a real `New-CimSession`
  with `New-CimSessionOption -UseSsl`, since `Get-CimInstance -ComputerName`
  alone always targets 5985). New switches: `-UseSSL` (skip the 5985 probe
  entirely) and `-SkipCertificateCheck`. **Security note**: the HTTPS probe
  performs FULL certificate validation by default and the script NEVER
  silently downgrades to unvalidated TLS - the cert-bypass transport is
  only ever attempted when `-SkipCertificateCheck` is explicitly passed,
  and logs a WARN when used. `Test-WSMan` has no `-SessionOption`
  parameter at all (verified against the installed cmdlet), so the
  cert-bypass probe has to open and immediately dispose a real
  `New-PSSession -UseSSL -SessionOption (New-PSSessionOption -SkipCACheck
  -SkipCNCheck -SkipRevocationCheck)` instead.
- **Timeout model - no per-phase failure inference, ever**: the orchestrator
  NEVER declares a failure from elapsed time or a transient probe failure
  by itself. The only two things that end monitoring are (a) Server B's
  own self-reported `Status=Failed` (relayed, not inferred), or (b) the
  overall `-TimeoutMinutes` (default 180) elapsing, which reports a
  neutral `Timeout` outcome - explicitly NOT `Failed` - telling you to just
  re-run to resume monitoring, since the upgrade may still be legitimately
  in progress. On top of that blanket timeout, `-PhaseStallWarningMinutes`
  (default 45) adds an escalating, purely INFORMATIONAL `WARN` if a single
  phase (e.g. Safe OS or First Boot) runs unusually long without changing -
  fires at 1x/2x/3x... the threshold, never stops or alters monitoring,
  and exists solely to avoid being blind for the full 180-minute window
  with zero signal either way. This deliberately avoids any race condition
  where the script could declare an issue before the target has had a fair
  chance to come back up.
- **Re-running after a Timeout exits the process entirely** - `-TimeoutMinutes`
  elapsing doesn't pause anything, it ends the PowerShell process (`exit 2`).
  "Re-run to resume monitoring" means literally invoking the same command
  again, starting a brand-new process. Its resume-detection (Section 2b)
  checks Server B's real state first: if still genuinely `InProgress`, it
  skips straight to a fresh monitoring loop; if it ALREADY reached a
  terminal `Completed`/`CompletedWithWarnings` state (e.g. it finished on
  Server B during the gap between the old process timing out and the
  manual re-run), it also skips re-staging/re-kickoff entirely and just
  reports the existing outcome on the next poll - re-launching `setup.exe`
  on an already-upgraded server would be pointless. Only a genuinely
  `Failed`/stale prior attempt falls through to a real fresh retry.
- **Retention/cleanup**: `Start-TargetUpgrade.ps1 -RetentionDays N` registers
  an `OSUpgradeAutoCleanup` scheduled task that runs `Remove-UpgradeArtifacts.ps1`
  once, N days after kickoff - only deletes if status is terminal.
- **Graceful failure on Server A**: pre-check failures on Server B are never
  re-thrown as raw exceptions on Server A - they're rendered as a clean
  banner, with SPECIFIC extra remediation steps when the cause is a pending
  reboot (reboot + re-run exact command).

## Known bugs found & fixed during lab testing (TestVM1)

> **Historical chronology:** Entries from this heading through the dated
> feature notes record the implementation as it existed when each issue was
> found. Cadences, file counts, progress formulas, and fallback sources in
> those entries may have been superseded. The architecture, key design
> decisions, and full phase list in this document describe the current system.

1. **`Get-DiskImage` with no `-ImagePath`** used to check for an
   already-mounted ISO → `-ImagePath` is mandatory, so PowerShell prompted
   interactively and hung. **Fix**: always call with the specific candidate
   ISO path; `.Attached` tells you if it's already mounted.
2. **`Get-WindowsImage -ImagePath <wim>` without `-Index`** only returns a
   lightweight listing - `EditionId`/`Version` are blank unless `-Index N` is
   also passed per image. Caused false "edition not present on this media"
   failures with a blank "Available editions:" list. **Fix**: enumerate
   indices first, then re-query each one with `-Index` for real metadata.
3. **CRITICAL - `$Args` parameter name collision**: an `Invoke-Command
   -Session` scriptblock had a parameter literally named `$Args`, which
   collides with PowerShell's automatic `$args` variable. `-ArgumentList`
   binding then fails **silently** (no error) - this dropped ALL pass-through
   parameters (`-IsoFolder`, `-RetentionDays`, `-SkipPatchCheckLab`, etc.)
   from the orchestrator to the target script, which silently ran on its own
   hardcoded defaults the whole time. **Fix**: renamed to `$ArgMap`. Verified
   via an isolated `Start-Job` test before/after the rename.
4. **Backslash is not an escape character in PowerShell** - a "re-run this
   command" hint used `\"..\"` inside a nested `$(...)` subexpression, which
   silently failed (non-terminating "term not recognized" error) instead of
   escaping anything. **Fix**: build the flag list as a plain array first,
   then join once - never nest escaped quotes inside `$()` inside a string.
5. **`HKLM\SAM`/`HKLM\SECURITY` registry export denied even as local Admin**
   - by design, these hives require `SeBackupPrivilege` to be explicitly
   *enabled* (Administrators hold the privilege but it's disabled by
   default). Added `Enable-BackupPrivilege` (P/Invoke `AdjustTokenPrivileges`)
   called once before the registry-hive backup loop in `Start-TargetUpgrade.ps1`.
   **Sub-bug caught during testing**: `AdjustTokenPrivileges` returns `TRUE`
   even when it silently fails to enable a privilege the token doesn't hold -
   must also check `GetLastWin32Error() == 1300` (`ERROR_NOT_ALL_ASSIGNED`).
   Verified empirically (non-elevated/UAC-filtered token correctly returns
   `False` after the fix; previously false-positived `True`).
6. **`reg.exe export` never actually consults `SeBackupPrivilege` at all** -
   discovered empirically (exported an HKCU test key successfully with zero
   privilege elevation), meaning enabling the privilege in fix #5 alone would
   NOT have fixed `HKLM\SECURITY` access denial, since `export` only walks a
   key via normal ACL-checked reads. `reg.exe save`, by contrast, calls
   `RegSaveKeyEx` which unconditionally REQUIRES `SeBackupPrivilege` to
   bypass the ACL, and produces a real, standard hive file (same format as
   the live `%windir%\System32\config\*` files) - a more robust
   disaster-recovery format than export's own proprietary container (only
   restorable via `reg import`). **Fix**: switched the registry-hive backup
   loop from `reg.exe export` to `reg.exe save` (kept the `.hiv` extension -
   it's now genuinely accurate). Trade-off accepted: `save` requires
   `SeBackupPrivilege` for ALL FOUR hives now (previously SYSTEM/SOFTWARE
   worked via `export` without needing it) - acceptable since the real
   deployment path (WinRM session as a genuine local Administrator) holds
   and can enable this privilege; only an interactive/UAC-filtered token
   (like the dev sandbox used for testing) would lack it.

7. **Monitoring UI clutter** - the original `Show-ProgressBar` used a manual
   `` `r `` + `Write-Host -NoNewline` ASCII bar to "overwrite" the progress
   line. On the real lab console this did NOT overwrite in place - every
   poll printed a brand-new line, and since `PhaseName`/`Status`/`Source`
   vary in length, each render left fragments of the previous (longer) line
   behind, producing garbled/repeated-line clutter. **Fix**: switched to
   PowerShell's native `Write-Progress` (a self-clearing dedicated UI
   region), removed the now-unneeded `Write-Host ""` spacer calls, and
   embedded `[NN%]` directly into the `-Status` text (the native bar's own
   percentage label can get clipped on narrow terminals, rendering as bare
   fill glyphs with no visible number).
8. **`$WINDOWS.~BT` present + no setup process ≠ "about to reboot"** - the
   Safe OS phase heuristic in `Update-UpgradeStatus.ps1` assumed "image
   staged but no `setup`/`SetupHost`/`SetupPrep` process" meant Server B was
   mid-reboot into WinPE. In one live run this was actually a **dead**
   `setup.exe`: it had been launched via plain `Start-Process` inside
   `Start-TargetUpgrade.ps1`'s `Invoke-Command -Session` (WinRM) remote
   runspace, which inherits a restricted/non-interactive window station -
   Windows Setup can silently fail or hang when launched this way (same
   class of issue as `psexec` without `-i`). Confirmed via a stale (11-day
   old) `setupact.log` and an unrelated Event 1074 pre-dating the launch.
   **Fix**: `setup.exe` is now launched via a locally-registered,
   immediately-triggered Scheduled Task (`OSUpgradeSetupLaunch`) instead,
   decoupled from the WinRM session; the script then polls `Get-Process` to
   confirm the real engine actually started.
9. **Edition-match precheck picked the wrong WIM index** on multi-edition
   media - e.g. matched Index 3 "Datacenter" (Core) when the live server
   actually has Index 4 "Datacenter (Desktop Experience)" (GUI). **Root
   cause**: Core and Desktop-Experience variants of the SAME edition share
   the identical `EditionId` string in the WIM (both `ServerDatacenter`) -
   only `InstallationType` (`Server` = GUI vs `Server Core`) differentiates
   them, and the old filter matched on `EditionId` alone then blindly took
   `$match[0]` (always the lower/Core index). **Fix**: now requires BOTH
   `EditionId` AND `InstallationType` to match; a same-edition-wrong-flavor
   case is now a clear `FAIL` (mismatched media could silently change the
   GUI state) instead of a false `PASS`.
10. **Local GPO backup folder can legitimately be empty** - an empty
    `GPO\GroupPolicy` backup after a run is expected/correct when the target
    has no Local GPO configured (no `gpt.ini`) - `robocopy /MIR` of an empty
    source just produces an empty destination, not a bug. Added a clear
    log line detecting/explaining this case, plus an **optional** `LGPO.exe`
    companion (Microsoft Security Compliance Toolkit) that, if the user
    supplies it next to the target-side scripts, produces a real portable/
    restorable Local GPO backup (`LGPO.exe /b`) and human-readable
    `Registry.pol` dumps (`/parse /m`) alongside the existing
    robocopy/secedit/gpresult steps.
11. **`setup.exe` self-cancelling ~30-40 min in, before ever reaching Safe
    OS/WinPE** - diagnosed via `SetupDiagResults.xml`/`setuperr.log` on
    TestVM1: `CMoSetupOneSettingsHelper...InitializeSettings: Result =
    0x80072EE2` (`ERROR_INTERNET_TIMEOUT`) - Setup's OneSettings
    telemetry/config call timed out because the lab VM has no outbound
    internet access (same `0x80072EE2` already seen in the WUA-search
    precheck WARN). ~37 minutes later: `...OnCancel: Result = 0x800704C7`
    (`ERROR_CANCELLED`) - Setup gave up entirely, ran SetupDiag, and exited
    - all **before any reboot** (`LastBootUpTime` unchanged), so it never
    reached Safe OS. The Safe OS phase heuristic misread "`$WINDOWS.~BT`
    present + no process" as "about to reboot" instead of "already gave
    up". **Fix**: added `/Telemetry Disable` to the `setup.exe` command line
    (confirmed as a real, documented switch via Microsoft Learn's "Windows
    Setup Command-Line Options") so Setup never attempts the
    network-dependent OneSettings call that was timing out.
12. **No automatic cleanup of a stale/abandoned prior attempt** - after a
    failure like #11, `Status` stays `InProgress` forever and re-running
    required a manual reset (unregister tasks, clear registry, rename
    `$WINDOWS.~BT`). **Fix**: added Section 1b to `Start-TargetUpgrade.ps1`
    - checks real activity evidence (live setup process, or `setupact.log`
    written within the last 20 min), not just the `Status` string, and
    either refuses to proceed (genuinely active) or auto-cleans the
    leftover state (not active) before starting fresh. The orchestrator's
    OWN resume-detection had the identical flaw (trusted `Status=InProgress`
    blindly and skipped invoking `Start-TargetUpgrade.ps1` entirely, so
    Section 1b never even got a chance to run) - fixed with the same
    liveness check there too.
13. **`setup.exe` failing with `0xC1900215` (`MOSETUP_E_NO_MATCHING_INSTALL_IMAGE`)**
    - confirmed via a full, fresh `setuperr.log`: `install.wim` has 4
    applicable images (Standard/Datacenter x Core/Desktop Experience) and
    `setup.exe` was never told which one to use. Per Microsoft's own
    `/ImageIndex` docs: "If multiple images are applicable and Windows
    Setup is invoked with `/Quiet`, Windows Setup will fail with error
    MOSETUP_E_NO_MATCHING_INSTALL_IMAGE (0xC1900215)" - exact match to what
    was observed (`ProductKey: SelectImageIndex... No SkuLib Upgrade
    edition available`). **Fix**: the edition-match precheck (bug #9) now
    stores its matched index in `$script:MatchedImageIndex`, and Section 5
    passes it explicitly via `/ImageIndex <N>` on the `setup.exe` command
    line. This is a distinct, deterministic failure independent of the
    OneSettings/network issue (#11) - both can occur separately.
14. **WUA patch-level precheck could hang 10-20+ minutes with zero visible
    progress** - `Microsoft.Update.Session`'s `.Search()` COM call has no
    built-in timeout, and on a server with no internet/WSUS route it
    exhausts its own internal retries before ever throwing, stalling the
    entire pre-check phase silently. **Fix**: wrapped in a `Start-Job`/
    `Wait-Job` with a 60-second hard timeout, falling through to the
    `Get-HotFix`-age fallback quickly instead of stalling indefinitely.
15. **Percentage could visibly regress** (e.g. `20% -> 3%`) when handing off
    from `Start-TargetUpgrade.ps1`'s initial placeholder to
    `Update-UpgradeStatus.ps1`'s live-parsed value from a different internal
    scale. **Fix**: the initial placeholder is now an honest `0%` (removes
    the collision at the source) instead of an arbitrary `20%`, and
    `Set-Phase` (in `Update-UpgradeStatus.ps1`) additionally clamps
    `PercentComplete` to never decrease while `Status=InProgress` (exempting
    terminal Failed/RolledBack, which correctly show `0%`).
16. **Added `PercentSource` field** (`Measured`/`Estimated`) alongside every
    `PercentComplete` write, for banking-grade audit transparency about
    which numbers are real live telemetry (regex-parsed from setupact.log,
    Downlevel/First Boot only) vs. best-effort milestone markers (every
    other phase, where no live data source can physically exist - e.g. Safe
    OS/WinPE has no telemetry at all, OOBE's hook fires once with no
    ongoing counter). Threaded through the registry, JSON, the CIM/DCOM
    reader, and the live progress bar display.
17. **`Get-CimInstance -Credential $Credential` threw "A parameter cannot be
    found that matches parameter name 'Credential'"** on every single final
    build-reconfirmation attempt (8x per run, ~2 min of WARN spam) whenever
    the orchestrator was run WITHOUT `-Credential` (the normal case for
    same-domain/already-elevated sessions) - CIM cmdlets, unlike most other
    `-Credential` parameters in PowerShell, do NOT silently accept an
    explicit `$null` value. Every other CIM/WinRM call in this script
    already guarded against this via conditional splatting; this one
    didn't. **Fix**: now splats `-Credential` conditionally, same as
    everywhere else - the bounded-retry fallback (#N/A, added earlier the
    same day) had been masking this by still completing successfully after
    8 failed attempts, so upgrades never actually failed because of it,
    just looked noisy.
18. **Services comparison flagged nearly ALL upgrade-related service churn
    as `RequiresAttention`**, including completely expected changes: a
    real customer test run showed 45 differences (per-user "template"
    services like `CDPUserSvc_33a6c` disappearing because their session
    suffix regenerated, on-demand/Manual services like `TrustedInstaller`/
    `wuauserv` simply not running at snapshot time, new OS-version services
    like Edge Update appearing) and EVERY one of them - including zero
    genuine regressions - tripped `RequiresAttention`, risking customer
    push-back on a successful upgrade. **Fix**: `Invoke-PostUpgradeValidation`
    now classifies each difference as ATTENTION (a service that was
    genuinely always-on - `Running`+`Automatic` - and is no longer
    running/present) vs INFORMATIONAL (per-user session-suffixed services,
    on-demand/Manual services, and well-known Windows self-managing
    services like `TrustedInstaller`/`wuauserv`/`sppsvc` that legitimately
    toggle their own state). Re-running the classification against that
    exact real 45-difference dataset now yields **0 attention items / 45
    informational** -> overall result `Consistent` instead of a scary
    `RequiresAttention`. New registry/JSON fields `ServicesAttentionCount`/
    `ServicesInfoCount`; the orchestrator's final banner now reads e.g.
    "Consistent - no attention items; 45 routine upgrade-related change(s)
    recorded for reference" instead of just the bare word `Consistent`.

19. **Orchestrator showed a misleading "[0% - n/a] Reachable via WinRM (no
    file/DCOM status source yet)"** for 28+ minutes straight in a real test
    run - even though the target had ALREADY finished a fully successful
    upgrade (confirmed via VM console: Windows Server 2022 Datacenter,
    build 20348.169). Two separate root causes, both fixed:
    - **No diagnostic trail**: `Read-RemoteFileWithTimeout` and
      `Get-RemoteStatusViaCimDcom` both silently swallowed every failure
      (`-ErrorAction SilentlyContinue` / bare `catch { return $null }`),
      so there was no way to tell WHY the file-share and CIM/DCOM channels
      never answered even once during that whole run. **Fix**: both now
      accept an optional `-ErrorDetail ([ref]...)` out-parameter capturing
      the real timeout/exception reason; `Get-UpgradeStatus` logs a single
      WARN (throttled to once per occurrence, not once per 15s poll) the
      first time WinRM is confirmed up but neither channel answers,
      naming the actual underlying error from each channel and pointing at
      SMB(445)/DCOM(135+dynamic) firewall rules as the likely cause when
      WinRM(5985/5986) is open but those aren't.
    - **Misleading hard-reset to 0%**: the display line
      `$pct = if ($status.PercentComplete) {...} else {0}` reset to a bare
      `0` on every poll that had no fresh number (e.g. exactly this
      WinRMOnly fallback), which looks exactly like "upgrade restarted /
      lost all progress" even though nothing regressed - a poll simply had
      no live reading that cycle. **Fix**: introduced sticky
      `$lastKnownPercent`/`$lastKnownPercentSource`, updated only when a
      poll has a REAL `PercentComplete`, and always displayed instead of a
      hard `0` - shown with a `"(cached)"` suffix on `PercentSource` when
      the value being displayed isn't from this cycle's live reading, so
      it's honest in both directions (never fakes a live number, never
      fakes a reset to zero).

20. **A real successful TestVM2 run (2019->2022) showed `OSUpgradeProgress.log`
    jumping straight from Downlevel Phase (96%) to Second Boot/OOBE (95%)**,
    with NO Safe OS or First Boot entries at all - and the orchestrator's
    own live log showed the exact same skip. Two DIFFERENT root causes:
    - **Safe OS (Phase 4) - structural, always missing from this log by
      design**: the Event-ID-1074 reboot-watcher scheduled task fires in
      the narrow pre-shutdown window right before the real reboot, so it
      deliberately runs a raw `cmd.exe /c reg.exe add ...` chain (not
      PowerShell) for speed/reliability - meaning it updates the LIVE
      registry correctly but can never call the `Set-Phase` function, which
      is the only place the `OSUpgradeProgress.log` mirror is written.
      **Fix**: the same cmd.exe chain now also appends one more `echo ...
      >> "<BackupFolder>\OSUpgradeProgress.log"` command (still zero
      PowerShell dependency), using the already-known backup folder path
      baked in at task-registration time. Deliberately omits a literal `%`
      character in the echoed text (writes "Percent=40" not "Percent=40%")
      since a lone `%` inside a `cmd.exe /c "..."` command line (as opposed
      to an actual .cmd/.bat file) has inconsistent/parser-dependent
      expansion behavior.
    - **First Boot (Phase 5) - a timing/luck gap, not structural**: this
      phase DOES go through `Set-Phase` properly (so it CAN log), but only
      runs via the 5-minute recurring `OSUpgradePhaseMonitor` task - which
      can't run at all during Safe OS/WinPE (no Task Scheduler service
      there). On a fast upgrade (this run: ~6 minutes total for Safe
      OS+First Boot+OOBE combined), the 5-min cadence can easily never land
      a poll while the machine is specifically in First Boot before the
      OOBE hook (`setupcomplete.cmd`) fires and jumps straight to Phase 6.
      **Fix**: shortened `OSUpgradePhaseMonitor`'s `RepetitionInterval` from
      5 to 2 minutes, meaningfully narrowing (not eliminating - First Boot
      could still theoretically complete in under 2 min) that blind spot.

21. **Confusing dual numbering + fabricated "Estimated" percentages that
    looked like regressions** - a real run's console showed raw
    `Phase=3 (Downlevel Phase) ... Percent=0 (Estimated)` immediately after
    Phase 2 had already reached 15%, right next to the orchestrator's own
    `Stage 3/3: Windows Setup Execution` line - two different, uncorrelated
    numbering schemes (internal Phase 1-7/99 vs customer-facing Stage 1/3-
    3/3) shown side by side with no connecting context, PLUS a genuine
    percentage regression. Two fixes:
    - **Terminology**: rather than renumbering the internal `Phase` field
      (deeply embedded in the registry/JSON schema, resume-detection logic,
      and both scripts - high risk, zero functional value to change now),
      `Set-Phase`'s own `Write-Log` line in BOTH scripts now prefixes every
      single phase-transition log line with `[$stageLabel]` too, e.g.
      `[Stage 3/3: Windows Setup Execution] Phase=3 (Downlevel Phase)...` -
      so the internal Phase number is now always shown WITH its Stage
      context, never standing alone and looking like a competing scheme.
    - **Root cause of the visible regression**: `Start-TargetUpgrade.ps1`'s
      OWN copy of `Set-Phase` (a separate function from
      `Update-UpgradeStatus.ps1`'s, since they run as different processes)
      was MISSING the monotonic-never-decreases-while-InProgress clamp that
      `Update-UpgradeStatus.ps1`'s copy already had - so its hardcoded
      Downlevel-kickoff `-PercentComplete 0` genuinely overwrote Phase 2's
      real 15% with a lower number. **Fix**: added the same clamp for
      parity. Additionally, per customer ask ("remove Estimated, keep only
      Measured"), went further and removed EVERY fabricated "Estimated"
      milestone/fallback percentage for Stage 3 sub-phases with no real
      telemetry or no telemetry YET (Downlevel-no-data-yet, Safe OS,
      First-Boot-no-data-yet, OOBE, and the controlled-reboot 25% guess) -
      those `Set-Phase` calls now simply omit `-PercentComplete` entirely,
      which (combined with `Set-Phase` already skipping the registry write
      whenever it's omitted) leaves the last REAL Measured value untouched
      and still displayed instead of a guessed number that only gets
      superseded moments later. Also removed the Event-1074 reg.exe
      chain's hardcoded `PercentComplete=40 (Estimated)` write for the same
      reason. Net effect: once the first real Measured reading appears
      (usually within seconds of Downlevel starting), the displayed
      percentage should never again show "(Estimated)" for the rest of
      Stage 3 - it either shows a fresh Measured reading, or the orchestrator's
      existing sticky/cached-carry-forward logic keeps showing the last real
      Measured one. Phase 1/2's own small milestone percentages (0/5/15%)
      were deliberately left as-is - those represent OUR OWN script's
      housekeeping progress, not a claim about "the actual OS upgrade",
      which is the customer's stated distinction.

22. **Phase 7 (Completed)'s 100% was still tagged `PercentSource="Estimated"`**
    by default (no `-PercentSource "Measured"` was ever passed on that call)
    - a small leftover inconsistency spotted while confirming the
    Estimated-removal work above: 100% at that point is a VERIFIED fact
    (post-upgrade validation already confirmed `currentBuild -eq
    targetBuild` locally), not a guess. **Fix**: both `Set-Phase -Phase 7`
    calls (`Completed` and `CompletedWithWarnings`) now explicitly pass
    `-PercentSource "Measured"`.

23. **Stage 1/2 (prechecks + backup) had zero GUI-side feedback** - they run
    entirely inside ONE blocking `Invoke-Command` call in the orchestrator's
    Section 3, so the only visible sign of life was Server B's own
    Write-Log/Write-Host lines streaming through live; the blue
    `Write-Progress` bar showed nothing at all for however many minutes that
    took. **Fix**: that same kickoff call is now issued via
    `Invoke-Command -AsJob` instead of synchronously; a loop polls
    `$job.State -eq 'Running'` every second, calling `Receive-Job` (WITHOUT
    `-Keep`, so each call only returns records not already returned - no
    duplicate re-printing) to both (a) keep replaying Server B's live
    Write-Host/Warning/Verbose output exactly as before (Receive-Job replays
    a job's streams through their normal channels) and (b) draw a
    spinner + elapsed-time `Write-Progress` bar ("Stage 1/3-2/3:
    Pre-Upgrade Assessment + Backup running on TargetComputer... \| Elapsed:
    MM:SS...") in between log lines. The genuine `[pscustomobject]@{Success;
    Error}` return value (the only object in the accumulated results with a
    `Success` property - Write-Host output never produces pipeline objects)
    is picked out after the job finishes, preserving the exact same
    `$remoteResult.Success`/`.Error` handling as before.

24. **The "Stage 3/3:" label disappeared from the GUI bar entirely during
    Safe OS/WinPE and other connectivity-gap windows** - noticed from a real
    run's screenshot where the bar showed a bare "Offline / Rebooting..."
    with no Stage prefix at all, even though it's always 100% certain to
    still be Stage 3 at that point (this fallback can only ever fire AFTER
    setup.exe has already launched - Stage 1/2 never reach this code path).
    Root cause: the 3 fallback status objects returned by `Get-UpgradeStatus`
    when WinRM/file/DCOM/ping can't answer (`WinRMOnly`, `PingOnly`/
    Heartbeat, and the full-`Offline` case) never included a `Stage` field
    at all, so `Show-ProgressBar`'s `-Stage` parameter just rendered blank.
    **Fix**: all 3 fallback objects now explicitly set
    `Stage = "Stage 3/3: Windows Setup Execution"`. Also clarified the
    wording of the Heartbeat/Offline `PhaseName` text to explicitly name
    "Safe OS/WinPE" (was the more generic "Transitioning..."/"Rebooting...")
    so a customer watching the bar immediately understands which part of
    the upgrade the silence corresponds to. Purely a label/wording fix - no
    behavior change; Server A still genuinely cannot talk to Server B
    during this window, that's unavoidable.

25. **A real run's GUI bar visibly DROPPED from 88% to 73% while still
    InProgress** - a genuinely fresh, non-null reading that was simply
    LOWER than a previous one (plausible causes: a stale SMB/DCOM read
    racing a concurrent registry write on Server B, or Windows Setup's own
    progress counter briefly dipping between internal sub-tasks within
    Downlevel). Server B's own `Set-Phase` clamp only protects against
    Server B regressing ITS OWN writes - it does nothing to protect Server
    A from an occasional stale/racy READ of an older value through a
    different channel than the one that produced the higher number. A
    visible regression looks exactly like something went wrong to anyone
    watching and directly damages confidence in the tool. **Fix**: Server
    A's own monitoring loop now ALSO clamps the displayed percentage to
    never decrease while `Status="InProgress"` (mirroring Server B's own
    rule, including the same exception - terminal Failed/RolledBack states
    still correctly show their real, lower value uncklamped).

26. **Architectural question raised**: should the console WAIT for /
    explicitly display a distinct "Second Boot completed" step instead of
    jumping straight from Downlevel/Heartbeat to "Success", given the VM
    console can still show "Please wait for the Group Policy Client" (and
    even another brief reconnect) minutes AFTER the orchestrator already
    printed its final summary? **Decision: keep the completion trigger
    exactly as-is, add a clarifying note instead.** "Completed" fires from
    Windows Setup's own documented `/PostOOBE` hook - Microsoft's own
    definition of "the upgrade finished" - plus a local build-number
    re-verification. Waiting for anything further (GP Client refresh, a
    possible extra reboot) has no natural/deterministic stopping point,
    since normal Windows machines do background policy/maintenance work on
    every boot regardless of whether an upgrade just happened - picking a
    later cutoff would make completion detection LESS reliable, not more.
    Instead, both `Completed` and `CompletedWithWarnings` outcomes now print
    an extra `Note:` line explaining that brief post-completion housekeeping
    is normal first-logon behavior, not evidence the upgrade itself is
    incomplete - managing customer perception without compromising the
    deterministic completion signal.

27. **Customer had to ask why Safe OS/First Boot weren't individually shown
    on the console, every time it happened** - the tool never explained
    this itself. **Fix**: the monitoring loop now tracks the last REAL
    numeric `Phase` actually read from a genuine status source (File/CIM-DCOM
    only - the synthetic WinRMOnly/Heartbeat/Offline fallbacks have no Phase
    number). Whenever a new real reading jumps by more than 1 (e.g. 3 ->
    6, meaning Safe OS/4 and First Boot/5 were never individually observed),
    it proactively logs a plain-language `NOTE:` explaining exactly which
    phase(s) were skipped and WHY (Safe OS = zero connectivity in WinPE;
    First Boot = can finish faster than the poll interval) - without the
    customer needing to ask or without you needing to explain it manually
    each time. Only applies to the normal 1-7 sequence; a jump to/from 99
    (RolledBack) is a different, already-explained branch, not a "missed
    phase" gap.

28. **Four polish issues found from a real run's transcript, all fixed
    together**:
    - A 19-SECOND "Offline" blip was followed by a generic "connectivity
      RESTORED" message with no indication of how brief it was - read in
      isolation it looked like a full Safe OS/WinPE reboot cycle had just
      completed, when a real reboot renders every channel unreachable for
      several MINUTES, not seconds. **Fix**: the connectivity-restored
      message is now duration-aware - it reports exactly how long the
      outage lasted and explicitly says a sub-60-second gap is "most
      likely a single transient network blip, NOT a genuine reboot",
      versus a longer gap being "consistent with a genuine Safe OS/WinPE
      reboot transition".
    - The skipped-phase `NOTE:` (bug #27) didn't distinguish "we saw a real
      outage in between, we just couldn't see the individual sub-phases"
      from the more surprising "no outage was observed at ALL, yet phases
      were still skipped" (meaning the whole reboot cycle completed faster
      than even one poll interval could catch full unreachability).
      **Fix**: the tool now tracks whether an outage occurred since the
      last real Phase reading and tailors the NOTE's wording accordingly.
    - The very first "Phase change detected" line always read `'' ->
      'X'`, which looked like a blank/missing value. **Fix**: initialized
      to `"(none - monitoring just started)"` instead of an empty string.
    - **Removed the fabricated Stage 1/2 milestone percentages (0%/5%/15%)
      entirely** - per direct feedback that an arbitrary number for
      prechecks/backup progress doesn't represent anything measurable the
      way Stage 3's real setup.exe telemetry does, and risks looking like
      meaningful data when it's really just a guess. Stage 1/2 now show
      Stage+Phase+Status with no percent number at all (the registry's
      display-fallback still resolves to a plain 0 on a fresh run, so
      nothing breaks downstream). Also aligned Phase 2's Failed-path
      percent from an inconsistent leftover "5" to "0", matching Phase 1's
      own Failed-path convention.

29. **A REAL, deeper bug behind bug #28's duration wording**: the log could
    show `Phase change detected: 'Safe OS/WinPE transition or reboot in
    progress...' -> 'Downlevel Phase'` - which LOOKS like the phase went
    backward (Safe OS -> Downlevel), something Windows Setup's own strictly
    linear model (Downlevel -> Safe OS -> First Boot -> OOBE) can NEVER
    actually do. **Root cause**: the synthetic Heartbeat/Offline fallback
    text asserts a SPECIFIC GUESSED phase ("Safe OS/WinPE...") as if it
    were a confirmed fact, when it's really just "connectivity is down, our
    best guess is Safe OS" - and that guess has been directly proven wrong
    in real runs (a short connectivity gap, then the REAL reading afterward
    showed Server B had never left Downlevel at all - the gap had some
    other cause, e.g. Setup's own internal network-stack work during
    Downlevel prep, or a transient VM/hypervisor blip). The old
    "Phase change detected" logic compared against whatever PhaseName text
    was last shown - including that unconfirmed guess - so "correcting" the
    guess with the real data looked exactly like an impossible backward
    transition. **Fix**: phase-change comparison/logging now tracks
    `$lastConfirmedPhaseName`, updated ONLY from real Phase readings
    (File/CIM-DCOM) - synthetic guess text is never compared against or
    logged as a "transition" at all (the existing Heartbeat/Offline WARN
    already communicates the connectivity-loss context adequately). Three
    outcomes on the next REAL reading: (a) genuinely different phase ->
    normal "Phase change detected" fires as before; (b) SAME phase as
    before the gap AND we just reconnected -> new explicit message: "Server
    B reconnected and confirms it is STILL in 'X' - the connectivity gap
    did NOT correspond to a confirmed phase change"; (c) same phase, no
    recent reconnect -> falls through to the existing stall-warning check
    as before. Also changed the GUI/console DISPLAY during a gap: instead
    of asserting the guessed phase, it now shows the last CONFIRMED phase
    tagged `(connectivity gap - phase UNCONFIRMED; ...)`, mirroring the
    same sticky-percent design pattern already used for `PercentComplete`.

    **Follow-up**: the very FIRST phase ever detected (always Downlevel)
    still logged as `Phase change detected: '' -> 'Downlevel Phase'` -
    there's nothing to "change" FROM at the very start, so an empty-looking
    left side is bound to raise a customer question. Fixed: `$lastConfirmedPhaseName`
    is now `$null` initially, and the very first real reading logs a plain
    `First phase detected: 'Downlevel Phase' (Status=InProgress)` instead
    of the misleading `'' -> 'X'` transition framing.

30. **Feature**: added `-FastPollIntervalSeconds` (default 5) - used ONLY
    while `Mode` is `Heartbeat` or `Offline` (WinRM down), reverting to the
    normal `-PollIntervalSeconds` (default 15) the instant `ActivePolling`
    resumes. A shorter interval specifically during a connectivity gap
    increases the odds of a poll actually landing during a brief window
    where the machine responds again (e.g. a short-lived First Boot state
    before the OOBE hook fires) - directly reduces (does not eliminate -
    First Boot could still be shorter than even 5 seconds on an extremely
    fast VM) the chance of missing an intermediate phase entirely, which
    bug #20/#27 already explain when it does happen.

31. **A new run still showed `[Stage 1/3: Pre-Upgrade Assessment] Phase=1
    ... Percent=0 (Estimated)`** despite bug #28's fix that was supposed to
    remove Stage 1/2's fabricated milestone percentages entirely. **Root
    cause**: omitting `-PercentComplete` correctly stopped WRITING a
    fabricated number to the registry, but the DISPLAY fallback logic
    added alongside it (`Get-UpgradeRegistryValue -Name "PercentComplete"
    -Default 0`) still defaulted to the hardcoded literals `0`/`"Estimated"`
    whenever nothing was stored yet - which on Phase 1's very first call
    ever (fresh registry, nothing to carry forward) reconstructed the exact
    same "Percent=0 (Estimated)" text the whole fix was meant to eliminate.
    **Fix**: the fallback now distinguishes "no real value has EVER been
    stored" (`$null` - print NO percent clause in the log line at all) from
    "a real value exists to carry forward" (print it, unchanged behavior).
    Fixed in BOTH `Set-Phase` copies (`Start-TargetUpgrade.ps1` and
    `Update-UpgradeStatus.ps1`, including its `OSUpgradeProgress.log`
    mirror line). Net effect: Phase 1/2 log lines now read e.g. `Phase=1
    (Pre-Upgrade Assessment) Status=InProgress` with no percent segment at
    all, until Update-UpgradeStatus.ps1's own Downlevel-phase detection
    finds a genuine Measured value and writes it for the first time.

32. **`Phase=3` still looked redundant/confusable right next to `Stage 3/3`**
    in the live console text (e.g. `[Stage 3/3: Windows Setup Execution]
    Phase=3 (Downlevel Phase) Status=InProgress ...`) - two different
    numbering schemes that don't actually correlate 1:1 (Phase 3 through 7,
    and 99, ALL map to the same `Stage 3/3`), so seeing "3" appear twice
    side by side looks like unintentional duplication even with bug #21's
    Stage-prefix fix already in place. **Fix**: dropped the bare `Phase=$Phase`
    number from the LIVE CONSOLE `Write-Log` text in both `Set-Phase`
    copies - now reads `[Stage 3/3: Windows Setup Execution] Downlevel
    Phase - Status=InProgress ...` (friendly name only, no raw number).
    The durable `OSUpgradeProgress.log` mirror file deliberately KEEPS the
    `Phase=N` reference (that's the technical/audit-trail file, a
    different audience than the live console), and the underlying `Phase`
    field itself is untouched in the registry/JSON for ServiceNow/technical
    consumption - this is purely a live-console text simplification.

33. **Live console/log text hardcoded "Server B" in several places**
    (`Start-RemoteUpgradeOrchestrator.ps1` and `Start-TargetUpgrade.ps1`) -
    fine for `PROJECT-NOTES.md`'s own architecture narrative (kept as-is
    there), but looks unprofessional/non-generic in actual runtime output
    shown to a customer. **Fix**: every `Write-Log` line that printed the
    literal string "Server B" now uses the real hostname instead
    (`$TargetComputer` in the orchestrator, `$env:COMPUTERNAME` in
    `Start-TargetUpgrade.ps1`) - e.g. "WinRM connectivity LOST on TestVM2 -
    ... while TestVM2 tears down networking..." instead of a mix of the
    real hostname and the generic "Server B" label in the same sentence.

34. **No prominent, unmistakable message when the target was ALREADY on the
    target OS** - a real run against a server that had already completed
    a prior upgrade only produced one somewhat buried `[SUCCESS]` log line
    ("`TestVM2` already reports a terminal Status=... from a prior run...")
    before falling through to the normal monitoring loop and final
    summary - it never clearly, immediately stated "this server is already
    on Windows Server 2022, nothing was done this run" in a way that's
    impossible to miss. **Fix**: the resume-detection check (Section 2b)
    now ALSO does a LIVE `Get-CimInstance Win32_OperatingSystem` query
    (not just trusting the stored registry value, for maximum
    trustworthiness) and prints a prominent banner the moment a terminal
    `Completed`/`CompletedWithWarnings` prior state is detected:
    ```
    ====================================================================
     TestVM2 IS ALREADY ON THE TARGET OS - NO UPGRADE ACTION TAKEN THIS RUN
    ====================================================================
     Current OS (live check)   : Microsoft Windows Server 2022 Datacenter (build 20348)
     Prior run outcome         : Status=CompletedWithWarnings (Phase=7 'Completed')
     Prior run last updated    : 2026-07-20 01:26:17
    ====================================================================
    ```
    Falls back to the stored `PostUpgradeOSCaption` registry value (with a
    note that the live re-check failed) if the live CIM query itself can't
    be reached for some reason.

## New features (2026-07-23, orphaned profile hygiene check)
- **Orphaned local user profile pre-check** (`Start-TargetUpgrade.ps1`,
  Section 2b, warning-only/non-blocking): enumerates every SID under
  `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList` that
  looks like a real user account (`S-1-5-21-*` - built-in/service SIDs are
  skipped entirely to avoid false positives), and tries to resolve each one
  via `[System.Security.Principal.SecurityIdentifier]::Translate()`. A SID
  that fails to resolve means the owning account (domain or local) no
  longer exists but its local profile registry entry was never cleaned up -
  a classic "orphaned account" hygiene issue. **Zero found -> `PASS`**
  (`No orphaned profile SIDs found under ProfileList.`). **One or more
  found -> `FAIL` (BLOCKING, changed from `WARN` on 2026-07-26 - see below)**
  - logs the count plus each SID and its `ProfileImagePath`, stores
  `OrphanedProfileCount` in the registry, and prints a full REVIEW-FIRST
  cleanup script to the console (inside a `====`-bordered banner) that a
  human can copy/paste and run at their own discretion. That printed script
  deliberately only removes the `ProfileList` registry entries (+ `.bak`
  counterparts) - it does **NOT** delete the actual `C:\Users\<name>`
  folders (real user data) itself; that's called out as a separate,
  explicit, higher-risk manual follow-up step with a "back up first"
  warning, never automated. Nothing here is ever auto-executed by the
  pre-check itself - detection/reporting only; a human must run the
  cleanup (or otherwise resolve the orphaned accounts) and then re-initiate
  the upgrade for this check to PASS.
  **Updated 2026-07-26 (customer request - "wildcard" cleanup)**: the
  printed script is now SELF-DISCOVERING instead of hardcoding the SIDs
  found in that one run - it re-scans `ProfileList` itself and removes
  WHATEVER is orphaned at the moment it's actually run, so the exact same
  copy-pasted script keeps working unchanged if different/additional
  accounts become orphaned later - no need to look up or type any SID by
  hand, one or a hundred, in one shot.
  **Changed 2026-07-26, second follow-up (explicit customer decision)**:
  initially designed as a non-blocking `WARN` (see above) - customer then
  explicitly asked for this to be a hard gate instead: "I do not want the
  script to proceed with the OS upgrade, I want the user to first delete
  orphaned user[s] and come back and initiate OS upgrade again." Changed
  the found-orphans branch from `WARN` to `FAIL`, which automatically
  routes it into the SAME aggregated hard-failure gate every other blocking
  check already uses (see the "confirmed existing behavior" note below) -
  no other logic needed changing. The evaluation-FAILURE path (couldn't
  even determine whether orphaned profiles exist, e.g. a registry read
  error) deliberately stays `WARN`, not `FAIL` - uncertainty about whether
  a problem exists is not the same as a confirmed finding, and shouldn't
  block the upgrade the same way an actual finding does.
  **Expanded 2026-09-09 (customer request)**: the single printed script was
  replaced by THREE explicitly-labelled remediation options in the blocking
  banner, so the admin can pick whichever fits: **Option 1** - per-SID
  `Remove-Item` commands emitted one block per orphaned account found (for
  removing only SOME of them), **Option 2** - the existing self-discovering
  copy/paste block that clears them all at once, and **Option 3** - a
  ready-to-run `Remove-OrphanedProfiles.ps1` that the pre-check now GENERATES
  on the target (written to `$PSScriptRoot`, i.e. the staging folder
  `C:\Temp\OSUpgradeStaging`, path also stored in registry value
  `OrphanCleanupScriptPath`) so there is no copy/paste at all. Consistent
  with the long-standing design, the generated file is written but NEVER
  executed - it also self-discovers at run time, refuses to run
  non-elevated, prints exactly what it will remove and requires the operator
  to type `YES` (unless `-Force`), touches only ProfileList registry entries
  (+ `.bak`), never `C:\Users\<name>` folders, and ends by telling the
  operator to re-run the OS upgrade. The orchestrator's own failure banner
  on Server A gained a matching orphaned-profile branch (alongside the
  existing pending-reboot one) that names the generated script's path and
  the exact re-run command; `$reRunCommand` was hoisted out of the
  pending-reboot branch so all three branches can print it.

**Confirmed existing behavior (2026-07-26, customer question)**: the
pre-check gate ALREADY runs every one of the checks to completion
regardless of individual failures (each check's own `try/catch` only
appends to `$hardFailures`/`$warnings` - none of them individually `throw`
or stop the script) - the single `throw "Pre-upgrade assessment failed:
..."` only fires once, at the very end, joining EVERY failed check's
reason together. So e.g. a pending-reboot failure does NOT stop the run
early - DISM, edition match, licensing, patch level, VMware Tools, RDS CAL,
orphaned profiles etc. all still execute, and the orchestrator's
"Reason(s):" bullet list already reports every failure at once (with extra
specific reboot-remediation guidance layered in ONLY when pending-reboot
happens to be among them) - exactly the "check everything, then tell me
all the open points in one shot" behavior requested. No code change was
needed for this.

## New features (2026-07-26, SFC /scannow + CBS.log check, DISM loosened to WARN)
- **Added a 13th pre-check: "System file integrity (SFC /scannow)"**
  (Section 2.5b, right after DISM ScanHealth) - runs `sfc /scannow` (unlike
  DISM ScanHealth, SFC can actually REPAIR corrupt protected files it finds,
  not just detect them), captures its output to
  `SfcScanNow_<RunStamp>.log`, and ALSO scans `C:\Windows\Logs\CBS\CBS.log`
  (the same underlying log both DISM and SFC write detailed per-file
  results to) for `[SR]` (System Repair/SFC-specific) lines mentioning an
  unrepairable/corrupt file - filtered to only lines timestamped DURING
  this specific scan (`CBS.log` is a large cumulative log spanning the
  whole machine lifetime, so an unscoped scan would pick up irrelevant
  historical noise), giving a supplementary count alongside SFC's own
  (sometimes vague) summary line. Classifies as: no violations -> `PASS`;
  found+auto-repaired, found+NOT fully repairable, couldn't run, or
  unparseable output -> all `WARN` (never blocks - see below for why).
- **DISM ScanHealth's corruption-detected and execution-failure branches
  changed from `FAIL` to `WARN`** - **explicit customer decision**: "for
  both DISM and sfc /scannow, you can display warning if you want any issue
  and proceed by displaying the warning." Previously DISM was a hard gate
  (matching Microsoft's own general guidance that component-store
  corruption is a common root cause of in-place-upgrade failures, and is
  worth blocking on) - now both DISM and SFC are non-blocking, consistent
  with each other, per direct instruction. Worth noting for the record:
  this is a real risk trade-off (unlike the orphaned-profiles check, which
  can never affect `setup.exe` itself, genuine system-file corruption CAN
  cause the actual upgrade to fail partway through) - flagged to the
  customer at the time, but implemented as directed since it was an
  explicit, clear instruction.
- `$totalPrecheckSteps` bumped from 12 to 13 to account for the new check
  (see the in-code maintenance comment above `Add-PreCheckResult` for the
  full current numbered list - keep it in sync going forward).

## New feature (2026-08-26, 14th precheck - block same-version/no-op upgrades)
- **Gap found from the same TestVM2 run**: none of the 13 existing prechecks
  verified the media is actually a NEWER OS version than what's currently
  installed - the "ISO edition matches current OS" check only verifies
  EditionId + InstallationType, which is trivially satisfied when the media
  IS the currently installed version. Result: a same-version repair-install
  ran to completion undetected, wasting ~40 minutes and producing an
  ambiguous SourceBuild==TargetBuild run that later broke phase detection
  (see the bug fix above).
- **Added precheck #14, "Target media build is newer than current OS
  build"** in `Start-TargetUpgrade.ps1`, evaluated right after the media's
  build number is derived (same place `TargetBuild` is set): compares the
  media's build number against the currently installed `CurrentBuildNumber`.
  **Explicit customer decision: hard FAIL** (not WARN) when the media build
  is not newer - this tool is for genuine version upgrades, not
  repair-installs, so an accidental same-version run should be blocked, not
  just flagged. Genuinely inconclusive cases (can't read install.wim/.esd,
  can't parse the version string, edition-match itself failed) stay WARN -
  consistent with the existing DISM/SFC/orphaned-profiles pattern of
  "uncertainty stays WARN, a confirmed finding is FAIL".
- `$totalPrecheckSteps` bumped from 13 to 14; the new check follows the
  exact same conditional structure as "ISO edition matches current OS" (one
  `Add-PreCheckResult` call fires per run, across all its branches).

## Bug found & fixed (2026-08-26, real TestVM2 run - stuck at Safe OS Phase forever)
- **Symptom**: a genuinely-completed upgrade (Hyper-V console confirmed the
  VM was fully up on the new OS, interactively usable) still showed the
  orchestrator stuck at "Safe OS Phase (pending/boot transition)" with a
  frozen `LastUpdated` timestamp, indefinitely. Ruled out network/firewall
  first (customer confirmed `Get-NetConnectionProfile` = DomainAuthenticated,
  `WinRM` service Running) - the LOCAL registry/JSON on the target itself
  were ALSO frozen at the same stale phase, proving this was not a Server A
  reachability problem at all.
- **Root cause**: this specific test upgraded Server 2022 -> Server 2022
  (same build number, `SourceBuild`==`TargetBuild`=="20348", since a
  different-version ISO wasn't available in the lab). `Update-UpgradeStatus.ps1`'s
  Main section decides "still on old OS" vs. "now on new OS" purely via
  `if ($currentBuild -eq $sourceBuild) { ...; return }` BEFORE ever checking
  `if ($currentBuild -eq $targetBuild) { ... }` (where First Boot/OOBE/
  Completed detection lives). Since `$currentBuild` is ALWAYS "20348" here -
  both before and after the real upgrade - the first branch matches forever
  and the script never reaches OOBE/Completed detection. Once Windows
  Setup's own cleanup removed `$WINDOWS.~BT`, execution fell into a final
  `else` that doesn't call `Set-Phase` at all, freezing the registry/JSON
  permanently even though `OSUpgradePhaseMonitor` kept firing every 2 min
  with zero effect.
- **Scope**: only affects a SAME-BUILD upgrade/refresh scenario (a lab-
  testing artifact here) - a genuine cross-version production upgrade
  (2019/2022 -> 2022/2025) would never hit this, since sourceBuild and
  targetBuild always genuinely differ there.
- **Fix**: added a build-number-INDEPENDENT short-circuit right after
  rollback detection and before the build-number branches: if
  `postoobe.marker` exists (an absolute, unambiguous signal that
  `setupcomplete.cmd`'s `/PostOOBE` hook already fired) and `$lastPhase`
  hasn't already reached 7, immediately treat this as OOBE-complete and run
  `Invoke-PostUpgradeValidation` - regardless of what the build-number
  comparison says. Section 1b already guarantees this marker is removed at
  the start of every fresh run, so its mere presence here can only mean
  THIS run's hook genuinely fired. No change to the normal (differing-
  build) case - this is purely an earlier, more-robust safety net.
- **Recovery for the already-stuck TestVM2 run**: re-copy the fixed
  `Update-UpgradeStatus.ps1` into `C:\ProgramData\OSUpgradeAutomation\Scripts\`
  on the target and let the still-registered `OSUpgradePhaseMonitor` task's
  next 2-minute tick pick it up (it will now correctly detect the existing
  `postoobe.marker` and complete validation).

## Bug found & fixed (2026-08-26, real TestVM2 run - stale cross-stage percentage)
- **Symptom**: seconds after Stage 2 (Backup) finished and setup.exe had
  just launched, the orchestrator's progress bar showed "Stage 3/3: Windows
  Setup Execution - [100% - Measured] Downlevel Phase" while the target VM
  console still visibly showed the OLD OS, not a reboot/Setup UI in progress -
  looked like Setup was already done when it had barely started.
- **Root cause**: `Set-Phase` (both scripts) intentionally OMITS writing
  `PercentComplete`/`PercentSource` to the registry when no fresh
  measurement exists yet (2026-07-20 fix, to avoid showing a fabricated
  number). The CONSOLE LOG text already correctly hid a stale value across a
  stage boundary via a `$storedStage -eq $stageLabel` guard - but
  `Write-StatusJson` and the orchestrator's CIM/DCOM registry read
  (`Get-RemoteStatusViaCimDcom`) both pull `PercentComplete`/`PercentSource`
  DIRECTLY from the raw registry, completely bypassing that guard. So the
  instant Stage 3/Downlevel began with no fresh reading yet, the registry
  still literally held Stage 2's ending values (`PercentComplete=100`,
  `PercentSource=Measured`, `PercentStage="Stage 2/3: Backup"`), and both
  the JSON file and the CIM/DCOM channel dumped that stale pair straight
  through, mislabeled under the brand-new `Stage 3/3`/`Downlevel Phase`.
- **Fix**: `Set-Phase` (both scripts) now clears `PercentComplete`/
  `PercentSource` from the registry the moment it detects it's entering a
  genuinely NEW STAGE (not just a new phase - phase transitions WITHIN
  Stage 3, e.g. Downlevel -> Safe OS, still intentionally carry the last
  real value forward) with no fresh percent supplied. This makes the
  console log, JSON file, and CIM/DCOM channel all agree "no measurement
  yet for this stage" instead of one channel silently disagreeing. No
  change to the intentional within-stage carry-forward behavior (Safe OS
  still shows the last real Downlevel reading, etc).

## New features (2026-08-26, System State backup added to Stage 2)
- **Added System State backup as backup task 8 of 8** (`$totalBackupSteps`
  bumped 7 -> 8) in `Start-TargetUpgrade.ps1`, right after the RDS CAL
  license DB backup step. First checks `Get-WindowsFeature -Name
  Windows-Server-Backup`; if not installed, runs `Install-WindowsFeature
  -Name Windows-Server-Backup` before proceeding (per explicit customer
  ask), then runs `wbadmin.exe start systemstatebackup -backupTarget:
  <drive> -quiet` (output redirected to `SystemStateBackup_<RunStamp>.log`).
- **Cannot literally live inside `$backupFolder`** - confirmed via
  Microsoft Learn ("wbadmin start systemstatebackup"): `-backupTarget` only
  accepts a drive letter/GUID-based volume or a UNC network share, never an
  arbitrary local subfolder path. Targeted at `$driveRoot` instead (the
  SAME drive that hosts every other backup this run, e.g. `D:`) as the
  closest possible match to "alongside the other backups" - wbadmin
  auto-creates `<drive>:\WindowsImageBackup\<ComputerName>\` there. A
  `SystemStateBackup_Location.txt` pointer file is left inside
  `$backupFolder` so anyone browsing the per-run folder can still find
  where the real data landed; the same path is also stored in the registry
  (`SystemStateBackupPath`).
- Non-blocking (`WARN`, not `FAIL`) on any failure - feature-install
  failure, wbadmin non-zero exit code, or any other exception - consistent
  with every other Section 3 backup task (a failed backup step logs and
  moves on, it does not abort the whole backup phase or the upgrade).

## New features (2026-08-26, RDS CAL license server version-compatibility check)
- **Enhanced the existing "RDS Session Host CAL license server check"**
  (still check #12 of 13, still WARN-only, no gate/percentage-count change)
  per a customer ask, confirmed against Microsoft's own documented RDS CAL
  version-compatibility rules (learn.microsoft.com/windows-server/remote/
  remote-desktop-services/rds-client-access-license): CALs are **not**
  backward compatible - a license server can only install/issue CALs for
  its OWN Windows Server version or an EARLIER one, never a later one. So
  once this session host is upgraded, its configured CAL license server(s)
  must (a) run an OS version >= the TARGET OS being upgraded to, and (b)
  already have CALs for that target OS version installed - otherwise
  clients lose the ability to obtain a valid RDS CAL once the post-upgrade
  licensing grace period ends.
- For every configured license server (`HKLM:\SYSTEM\CurrentControlSet\
  Control\Terminal Server\RCM\Licensing Core\LicenseServers`), the check now
  makes a best-effort remote `Get-CimInstance Win32_OperatingSystem` call
  (bounded by a 15s `Start-Job`/`Wait-Job` timeout, same defensive pattern
  as the WUA patch-level search - an unreachable/firewalled license server
  can never stall the pre-check phase) and compares its `BuildNumber`
  against this run's `TargetBuild` (already derived earlier by the ISO
  edition-match check). Each server is classified `INCOMPATIBLE` (older
  build than the target), `OK` (same/newer - still reminds the admin to
  confirm CALs for the target OS are actually installed there), or
  "could not verify" (unreachable/timeout/no target build known yet) -
  all folded into one combined `Detail` string on the single WARN result
  (still exactly one `Add-PreCheckResult` call per run, same as before).
  Deliberately stayed **WARN, not FAIL** - this remains a licensing/
  compliance concern (same category as OS activation), and the remote
  query itself may not always be possible depending on network/WMI
  reachability to a third machine, so a failed lookup must not block the
  upgrade.

## New features (2026-07-28, DISM/SFC reverted from WARN back to hard-blocking FAIL)
- **Reverted the 2026-07-26 WARN-only experiment** - **explicit customer
  decision**, agreeing with the risk trade-off flagged at the time: both
  DISM ScanHealth's confirmed-corruption branch AND SFC /scannow's two
  confirmed-corruption branches (found+auto-repaired, found+NOT fully
  repairable) are now `FAIL` again (hard-blocking), same as before
  2026-07-26. Only genuinely INCONCLUSIVE outcomes stay `WARN` - DISM/SFC
  failing to run at all, unparseable output, or SFC reporting it couldn't
  perform the operation (e.g. another servicing op in progress/Safe Mode
  required) - since uncertainty about whether a problem exists is not the
  same as a confirmed finding (same reasoning already used for the
  orphaned-profiles evaluation-failure path).
- **No change needed to the "run every check, then report all failures
  together" gate behavior** - this was already how `Add-PreCheckResult`/
  `$hardFailures`/the single aggregated `throw` in Section 2c worked (see
  the 2026-07-26 "Confirmed existing behavior" note above): every one of
  the 13 checks still runs to completion regardless of individual
  pass/warn/fail outcomes, and the orchestrator's existing "Reason(s):"
  banner + "ACTION REQUIRED: Resolve the reason(s) listed above... then
  re-run this same command" messaging already tells the admin to close out
  every listed failure item before re-initiating the upgrade - this now
  applies to DISM/SFC corruption findings again, same as any other hard
  failure (orphaned profiles, pending reboot, edition mismatch, etc.).


## New features (2026-07-24, task-count-based Stage 1/2 percentages)
- **Stage 1 (Pre-Upgrade Assessment) and Stage 2 (Backup) now report a real,
  climbing percentage** instead of no percent at all (which is what bug
  #28/#31 deliberately left them at, since fabricated milestone numbers
  weren't meaningful) - customer proposed a genuinely measurable
  alternative: count of discrete checks/tasks completed. `Add-PreCheckResult`
  (Stage 1, 12 named checks - DC/cluster/diskspace/reboot/DISM/setup.exe-
  located/edition/licensing/patch/VMware-Tools/RDS-CAL/orphaned-profiles)
  and the new `Update-BackupProgress` helper (Stage 2, 7 named tasks -
  services snapshot/registry hives/GPO robocopy/LGPO.exe/secedit/gpresult/
  RDS CAL DB) each increment a running counter and call `Set-Phase` with
  `-PercentComplete [math]::Min(100, 100 * done/total) -PercentSource
  "Measured"` after every single check/task, regardless of PASS/WARN/FAIL
  (a check that failed was still WORKED THROUGH - it's an accurate unit of
  completed effort either way). `Notes` on each call reads e.g. "Task 3/7
  complete: Registry hives backup" for extra clarity in the console/log.
  **Maintenance note**: `$totalPrecheckSteps` (12) and `$totalBackupSteps`
  (7) are explicit constants with a comment listing exactly which checks/
  tasks they count - bump both the number AND the comment if a check/task
  is ever added or removed, since there's no dynamic way to auto-detect
  this from the procedural code structure.
- **Fixed a real design conflict this surfaced**: the existing monotonic
  "never decreases while InProgress" clamp (bug #25) was GLOBAL across the
  whole run, sharing one `PercentComplete` registry value for every phase -
  fine when only Stage 3 had a real percentage, but as soon as Stage 1/2
  ALSO got real (independently-scaled) percentages, the clamp would have
  wrongly forced Stage 2's fresh start (e.g. 14% on its first completed
  task) up to Stage 1's ending 100%, and later forced Stage 3 Downlevel's
  own genuinely-lower first real reading (e.g. 15%) up to Stage 2's ending
  100% too - completely defeating each stage's independent 0-100 scale.
  **Fix**: added a `PercentStage` registry value (internal bookkeeping,
  not exposed in the JSON) recording which Stage's percentage is currently
  stored; the clamp - and the carry-forward DISPLAY fallback used during
  Safe OS/OOBE/no-data-yet gaps - now both only apply when the stored value
  belongs to the SAME stage as the current call. Within Stage 3 itself
  (Phases 3-7/99 all share one stageLabel) this is a complete no-op - the
  existing cross-phase carry-forward behavior there is unchanged; it only
  ever kicks in to correctly block carry-forward ACROSS a stage boundary.
- **GUI progress bar during Stage 1/2 now shows a REAL, filling percentage**
  (not just the spinner/elapsed-time indeterminate bar) - the orchestrator's
  Stage 1/2 blocking-call loop (Section 3) now also polls Server B's
  `upgrade_status.json` every ~3 seconds via the existing
  `Read-RemoteFileWithTimeout` helper (a plain SMB file read - NOT the
  heavier multi-channel `Get-UpgradeStatus`, since `$session` is already
  busy running the kickoff job for the whole duration of this loop and
  can't service a second concurrent command), extracting
  `PercentComplete`/`PhaseName`. Sticky between polls (keeps showing the
  last good value on a transient/partial-write read failure) and shows no
  percentage at all (indeterminate bar) until the very first successful
  read - same "never fake a number" principle used everywhere else. Status
  text now reads e.g. `| [42%] Elapsed: 01:23 (Registry hives backup) - ...`.
  **Regression caught before it shipped**: `Read-RemoteFileWithTimeout` was
  originally defined in "Section 4 - Monitoring Loop Functions", AFTER
  Section 3 in the script's linear execution order - PowerShell does not
  hoist function definitions, so calling it from Section 3 would have
  failed at runtime with "term not recognized" the first time this code
  path actually ran. Fixed by relocating just that one function's
  definition to before Section 3.

## New features (2026-07-20, progress-accuracy + stage grouping)
- **Adopted Microsoft's documented `HKLM:\SYSTEM\Setup\mosetup\Volatile\SetupProgress`
  registry value** (REG_BINARY, 0-100, confirmed via Microsoft Learn's
  "Windows 10 upgrade issues troubleshooting" article) as the new
  top-priority source in `Get-SetupProgressPercent` (`Update-UpgradeStatus.ps1`).
  The original assumption that this represented one continuous end-to-end
  0-100 arc was corrected on September 30 after the supplied log showed
  Downlevel reaching 100 before reboot. MoSetup is now phase-scoped.
  `ChildCompletion`/arbitrary log-percentage fallbacks remain excluded;
  missing telemetry retains the last verified value with freshness metadata.
- **Stage 1/2/3 grouping**: the shared `OSUpgradeStatus.ps1` `Set-Phase`
  function computes and persists a `Stage`
  registry/JSON value - "Stage 1/3: Pre-Upgrade Assessment" (Phase 1),
  "Stage 2/3: Backup" (Phase 2), "Stage 3/3: Windows Setup Execution"
  (Phases 3-7, i.e. Downlevel -> Safe OS -> First Boot -> OOBE -> Completed),
  with a "(Rolled Back)" suffix for Phase 99. The orchestrator's
  `Get-RemoteStatusViaCimDcom` reads this field too, and `Show-ProgressBar`
  now prefixes its `Write-Progress` status text with it (e.g. "Stage 3/3:
  Windows Setup Execution - [42% - Measured] Downlevel Phase ..."), and the
  CLI "Phase change detected" log line is prefixed with `[Stage]` too - so
  it's immediately obvious at a glance which of the 3 broad stages is
  running, on top of the existing granular phase/percent detail.

## New features (2026-07-18, customer usability asks)
- **Upgrade-path banner**: as soon as the ISO/edition match precheck (bug
  #9) confirms a match, `Start-TargetUpgrade.ps1` now flashes a prominent
  "UPGRADE PATH CONFIRMED" banner showing `Current OS : <caption> (build
  NNNNN)` / `Target OS : <friendly image name> (build NNNNN)` - the
  earliest honest point this info is fully known, rather than only quietly
  logging it later during baseline recording. `TargetOSCaption` also
  stored in the registry/JSON so the orchestrator can surface it too.
- **Licensing precheck is now non-blocking**: an unactivated OS is a
  licensing/compliance concern, not a technical reason to refuse to
  upgrade a server that would otherwise upgrade fine - changed from a hard
  `FAIL` to a `WARN`, recording `PreUpgradeLicenseStatus` for later
  reference. `Invoke-PostUpgradeValidation` now ALWAYS produces an explicit
  `LicenseRecommendation` string, refined into 4 distinct cases rather than
  a generic "licensed = fine" (this script never activates the OS itself,
  and in-place upgrades commonly reset/require activation regardless of
  prior state, so "was licensed, still licensed" alone isn't very
  meaningful - what matters is whether the UPGRADE ITSELF plausibly caused
  a regression):
  - Licensed before AND after -> "No action needed."
  - NOT licensed before, Licensed after -> "commonly auto-activated via
    KMS/AD-Based Activation after reboot. No action needed."
  - Licensed before, NOT licensed after -> flagged as a POSSIBLE
    upgrade-caused regression - "RECOMMENDATION: investigate and
    re-activate... before closing this change."
  - NOT licensed before OR after -> explicitly labeled a PRE-EXISTING
    condition the upgrade did NOT cause - "RECOMMENDATION: activate...
    as a standard part of closing this change" (not alarming, just a
    routine follow-up).
  Surfaced as its own permanent line in the orchestrator's final summary
  (`Licensing/Activation : ...`), not folded silently into Notes.

All fixes verified via `[System.Management.Automation.Language.Parser]::ParseFile()`
syntax checks plus isolated `Start-Job`/standalone-script empirical tests
before being applied to the real files.

## Prior related work (reference only, not part of this solution)
`OSUpgradeAutomation/` (sibling folder, no "1" suffix) - an earlier
BigFix-oriented design using the same registry-tracking pattern this solution
was based on/extended from. Has its own `README.md`,
`Get-OSUpgradePhaseStatus.ps1`, `Remove-OSUpgradeArtifacts.ps1`, hooks. Useful
for cross-referencing phase-detection heuristics, but not actively maintained
alongside this solution.

## Full phase list
| # | Name | Meaning | Percent behavior |
|---|------|---------|-----------|
| 1 | Pre-Upgrade Assessment | Sixteen checks, including disk dirty bits and independent profile inventory | Local task count maps into 0-10 overall |
| 2 | State & Policy Backup | Eight backup units saved to `D:\UpgradeBackup` / `WindowsImageBackup` | Local task count maps into 10-25 overall |
| 3 | Downlevel Phase | Source build; Setup launched through `OSUpgradeSetupLaunch` | MoSetup maps into 25-50 overall; otherwise carry the last sample |
| 4 | Safe OS Phase | Actual execution log confirms WinPE work, usually retrospectively | 50-70 weighting; no live progress invented during the blind window |
| 5 | First Boot Phase | New build/Setup state or confirmed execution history | Phase-local MoSetup maps into 70-85; otherwise a confirmed boundary/carry-forward |
| 6 | Second Boot (OOBE) Phase | OOBE flags/execution history; completion via hook or verified fallback | 85-95; 95 at Setup completion, then validation |
| 7 | Post-Upgrade Validation / Completed | Build, edition, activation, and services validation | 95 while validating; 100 only for `Completed`/`CompletedWithWarnings` |
| 99 | Rolled Back / Failed | `/PostRollback` fired; SetupDiag copied if present | Terminal status retains the highest verified overall percentage and sample timestamp |

## Open items / not yet done
- No automated end-to-end test of a full upgrade run to completion yet
  (testing so far has hit real issues at the Downlevel/Safe OS boundary on
  `TestVM1`, now fixed - a full completed run is still pending).
- Post-upgrade validation's `$criticalServices` list in
  `Update-UpgradeStatus.ps1` is a generic placeholder (`RpcSs`, `EventLog`,
  `Winmgmt`) - tune per actual server role before production use.
