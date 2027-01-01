-------------------- MODULE CrossProcessLockingAndLogs --------------------
(*
REFINEMENT MAPPING
  CrossProcessLockingAndLogs models two independent cross-process lock domains
  (parentDir lock file vs tempDir fallback lock file), unlocked post-release
  log retention pruning, cold-start atomic snapshot replacement, post-commit
  backup deletion handling, daily log BOM emission, and log-batch Exit hygiene.

  Variables -> source state:
    pc                    -> Worker execution phase
    parentLockHolder      -> Process holding <parentDir>/.Prefix_<hash(leaf)>.lock (BridgeWatcher/Private/Write-BridgeLog.ps1:L282-L305)
    tempLockHolder        -> Process holding <Temp>/.Prefix_<hash(fullKey)>.lock (Write-BridgeLog.ps1:L282-L305)
    tempLockFilePresent   -> Existence of active temp-domain lock file on disk (Write-BridgeLog.ps1:L391-L397)
    parentDirState        -> Filesystem state of lock parent dir ("Exists", "Missing", "Blocked")
    snapPresent           -> Existence of bridge_status.json (BridgeWatcher/Private/Export-BridgeStatusJson.ps1:L183-L206)
    tmpPresent            -> Existence of staged *.tmp file (Export-BridgeStatusJson.ps1:L177-L193)
    bakPresent            -> Existence of *.bak file (Export-BridgeStatusJson.ps1:L184, L194-L205)
    committedExportResult -> Reported result of committed snapshot write ("None", "Success", "FalseFailure") (Export-BridgeStatusJson.ps1:L195)
    snapVersion           -> Monotonic committed snapshot version (0..2)
    durableSnapVersion    -> Power-loss-durable snapshot version on disk (0..2)
    committedVersion      -> Version reported as committed to callers (0..2)
    tmpFlushed            -> Whether staged *.tmp was flushed via FileStream.Flush(true) (Export-BridgeStatusJson.ps1:L34)
    parentDirSynced       -> Whether parent directory was fsynced after atomic rename (Export-BridgeStatusJson.ps1:Sync-BridgeParentDirectory, Update-BridgeStatus.ps1:Invoke-BridgePendingFileMove)
    crashBudget           -> Remaining simulated OS power-loss events (0..1)
    logBomCount           -> Number of UTF-8 BOMs written to daily log file (0..2)
    logFileCreated        -> Whether today's daily log file already has non-empty content
    batchDepth            -> $script:BridgeLogBatchDepth per worker poll (Write-BridgeLog.ps1:L28-L30, Update-BridgeStatus.ps1:L1176-L1279)

  Atomic actions -> source ranges:
    RequestLock                    -> Wait-BridgePathLock entry (Write-BridgeLog.ps1:L321)
    CreateMissingParentAndAcquire  -> Directory.CreateDirectory + File.Open (Write-BridgeLog.ps1:L280-L347)
    AcquireParentLock              -> Parent lock acquisition (Write-BridgeLog.ps1:L342-L347)
    FallbackTempLockWhenBlocked    -> Silent fallback to GetTempPath() (Write-BridgeLog.ps1:L282-L305)
    StageTempSnapshot              -> Write-BridgeTempFile with FileStream.Flush(true) (Export-BridgeStatusJson.ps1:L17-L40)
    ColdStartNonAtomicRace         -> Check-then-Move-Item -Force delete window (Export-BridgeStatusJson.ps1)
    AtomicReplaceSuccess           -> File.Move(..., $true) / File.Replace (Export-BridgeStatusJson.ps1:Invoke-BridgeFileReplace)
    SyncParentDirectory            -> Sync-BridgeParentDirectory via POSIX open/fsync/close (Export-BridgeStatusJson.ps1, Update-BridgeStatus.ps1)
    PowerLossCrash                 -> Simulated OS power loss dropping unflushed temp writes and unsynced directory renames
    AtomicReplaceFailLeavingBackup -> File.Replace failure leaving backup
    RestoreBackupSnapshot          -> Backup restore in finally
    AppendDailyLog                 -> Add-BridgeLogLine (Write-BridgeLog.ps1:L249-L252)
    ReleaseLock                    -> $lockStream.Dispose() + Exit-BridgeLogBatch
    PruneExpiredLogsAfterRelease   -> Remove-BridgeExpiredLogFile after lock release
    ParentDirRemovedBetweenRuns    -> External directory removal
    ParentDirBlockedBetweenRuns    -> External directory permission/mount fault

  External boundary assumptions:
    - Real Linux syscall ordering (fsync(tmp_fd) < rename < fsync(parent_dir_fd)) is empirically verified by Tests/E2E/run-durability-strace.sh under strace.
    - CrossProcessLockingAndLogs.cfg uses weak fairness (WF_vars) for SystemLockProgress and HolderAlwaysReleases.
      CrossProcessLockingFairness.cfg intentionally uses strong fairness (SF_vars) under SpecWithJitterFairness
      to model Wait-BridgePathLock's randomized retry jitter (Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 40))
      when checking per-worker NoWorkerStarvation.
*)
EXTENDS Integers

CONSTANTS
    Workers,
    GuardNoTempLockFallback,
    GuardNeverPruneTempLock,
    GuardAtomicColdStartMove,
    GuardSafeBackupDelete,
    GuardSafeBatchExitAndDrain,
    GuardPowerLossFsync

VARIABLES
    pc,
    parentLockHolder,
    tempLockHolder,
    tempLockFilePresent,
    parentDirState,
    snapPresent,
    tmpPresent,
    bakPresent,
    committedExportResult,
    snapVersion,
    durableSnapVersion,
    committedVersion,
    tmpFlushed,
    parentDirSynced,
    crashBudget,
    logBomCount,
    logFileCreated,
    batchDepth

vars == <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
          parentDirState, snapPresent, tmpPresent, bakPresent,
          committedExportResult, snapVersion, durableSnapVersion,
          committedVersion, tmpFlushed, parentDirSynced, crashBudget,
          logBomCount, logFileCreated, batchDepth>>

PCs == {"Idle", "Acquiring", "CS", "WritingTmp", "SyncingDir", "Restoring", "Done"}
CSStates == {"CS", "WritingTmp", "SyncingDir", "Restoring", "Done"}
ParentStates == {"Exists", "Missing", "Blocked"}
ExportResults == {"None", "Success", "FalseFailure"}

HoldsAnyLock(w) == parentLockHolder = w \/ tempLockHolder = w

TypeOK ==
    /\ pc \in [Workers -> PCs]
    /\ parentLockHolder \in (Workers \cup {"None"})
    /\ tempLockHolder \in (Workers \cup {"None"})
    /\ tempLockFilePresent \in BOOLEAN
    /\ parentDirState \in ParentStates
    /\ snapPresent \in BOOLEAN
    /\ tmpPresent \in BOOLEAN
    /\ bakPresent \in BOOLEAN
    /\ committedExportResult \in ExportResults
    /\ snapVersion \in 0..2
    /\ durableSnapVersion \in 0..2
    /\ committedVersion \in 0..2
    /\ tmpFlushed \in BOOLEAN
    /\ parentDirSynced \in BOOLEAN
    /\ crashBudget \in 0..1
    /\ logBomCount \in 0..2
    /\ logFileCreated \in BOOLEAN
    /\ batchDepth \in [Workers -> 0..1]

Init ==
    /\ pc = [w \in Workers |-> "Idle"]
    /\ parentLockHolder = "None"
    /\ tempLockHolder = "None"
    /\ tempLockFilePresent = TRUE
    /\ parentDirState = "Missing"
    /\ snapPresent = TRUE
    /\ tmpPresent = FALSE
    /\ bakPresent = FALSE
    /\ committedExportResult = "None"
    /\ snapVersion = 0
    /\ durableSnapVersion = 0
    /\ committedVersion = 0
    /\ tmpFlushed = FALSE
    /\ parentDirSynced = FALSE
    /\ crashBudget = 1
    /\ logBomCount = 0
    /\ logFileCreated = FALSE
    /\ batchDepth = [w \in Workers |-> 0]

RequestLock(w) ==
    /\ pc[w] = "Idle"
    /\ pc' = [pc EXCEPT ![w] = "Acquiring"]
    /\ batchDepth' = [batchDepth EXCEPT ![w] = 1]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, tmpPresent, bakPresent,
                   committedExportResult, snapVersion, durableSnapVersion,
                   committedVersion, tmpFlushed, parentDirSynced, crashBudget,
                   logBomCount, logFileCreated>>

CreateMissingParentAndAcquire(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Missing"
    /\ parentLockHolder = "None"
    /\ parentDirState' = "Exists"
    /\ parentLockHolder' = w
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ UNCHANGED <<tempLockHolder, tempLockFilePresent, snapPresent, tmpPresent,
                   bakPresent, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated,
                   batchDepth>>

AcquireParentLock(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Exists"
    /\ parentLockHolder = "None"
    /\ parentLockHolder' = w
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ UNCHANGED <<tempLockHolder, tempLockFilePresent, parentDirState, snapPresent,
                   tmpPresent, bakPresent, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated,
                   batchDepth>>

FallbackTempLockWhenBlocked(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Blocked"
    /\ tempLockHolder = "None"
    /\ IF GuardNoTempLockFallback
       THEN /\ tempLockHolder' = tempLockHolder
            /\ tempLockFilePresent' = tempLockFilePresent
            /\ pc' = [pc EXCEPT ![w] = "Idle"]
            /\ batchDepth' = [batchDepth EXCEPT ![w] = 0]
       ELSE /\ tempLockHolder' = w
            /\ tempLockFilePresent' = TRUE
            /\ pc' = [pc EXCEPT ![w] = "CS"]
            /\ batchDepth' = batchDepth
    /\ UNCHANGED <<parentLockHolder, parentDirState, snapPresent, tmpPresent,
                   bakPresent, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated>>

StageTempSnapshot(w) ==
    /\ pc[w] = "CS"
    /\ HoldsAnyLock(w)
    /\ ~tmpPresent
    /\ ~bakPresent
    /\ tmpPresent' = TRUE
    /\ tmpFlushed' = GuardPowerLossFsync
    /\ parentDirSynced' = FALSE
    /\ committedExportResult' = "None"
    /\ pc' = [pc EXCEPT ![w] = "WritingTmp"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, bakPresent, snapVersion,
                   durableSnapVersion, committedVersion, crashBudget,
                   logBomCount, logFileCreated, batchDepth>>

ColdStartNonAtomicRace(w) ==
    /\ pc[w] = "WritingTmp"
    /\ HoldsAnyLock(w)
    /\ tmpPresent
    /\ IF GuardAtomicColdStartMove
       THEN /\ snapPresent' = snapPresent
            /\ bakPresent' = bakPresent
            /\ tmpPresent' = tmpPresent
       ELSE /\ snapPresent' = FALSE
            /\ bakPresent' = FALSE
            /\ tmpPresent' = TRUE
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated,
                   batchDepth>>

AtomicReplaceSuccess(w) ==
    /\ pc[w] = "WritingTmp"
    /\ HoldsAnyLock(w)
    /\ tmpPresent
    /\ LET nextV == IF snapVersion < 2 THEN snapVersion + 1 ELSE 2
       IN /\ tmpPresent' = FALSE
          /\ snapPresent' = TRUE
          /\ bakPresent' = FALSE
          /\ snapVersion' = nextV
          /\ parentDirSynced' = FALSE
          /\ IF GuardPowerLossFsync
             THEN /\ committedExportResult' = "None"
                  /\ committedVersion' = committedVersion
                  /\ pc' = [pc EXCEPT ![w] = "SyncingDir"]
             ELSE /\ committedExportResult' = IF GuardSafeBackupDelete THEN "Success" ELSE "FalseFailure"
                  /\ committedVersion' = nextV
                  /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, durableSnapVersion, tmpFlushed, crashBudget,
                   logBomCount, logFileCreated, batchDepth>>

SyncParentDirectory(w) ==
    /\ pc[w] = "SyncingDir"
    /\ HoldsAnyLock(w)
    /\ parentDirSynced' = TRUE
    /\ durableSnapVersion' = IF tmpFlushed THEN snapVersion ELSE durableSnapVersion
    /\ committedVersion' = snapVersion
    /\ committedExportResult' = IF GuardSafeBackupDelete THEN "Success" ELSE "FalseFailure"
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, tmpPresent, bakPresent,
                   snapVersion, tmpFlushed, crashBudget, logBomCount,
                   logFileCreated, batchDepth>>

PowerLossCrash ==
    /\ crashBudget > 0
    /\ (tmpPresent \/ parentLockHolder # "None" \/ tempLockHolder # "None" \/ committedExportResult = "Success")
    /\ crashBudget' = crashBudget - 1
    /\ pc' = [w \in Workers |-> "Idle"]
    /\ parentLockHolder' = "None"
    /\ tempLockHolder' = "None"
    /\ batchDepth' = [w \in Workers |-> 0]
    /\ tmpPresent' = FALSE
    /\ bakPresent' = FALSE
    /\ tmpFlushed' = FALSE
    /\ parentDirSynced' = FALSE
    /\ snapPresent' = TRUE
    /\ snapVersion' = IF (parentDirSynced /\ tmpFlushed) THEN snapVersion ELSE durableSnapVersion
    /\ UNCHANGED <<tempLockFilePresent, parentDirState, committedExportResult,
                   durableSnapVersion, committedVersion, logBomCount, logFileCreated>>

AtomicReplaceFailLeavingBackup(w) ==
    /\ pc[w] = "WritingTmp"
    /\ HoldsAnyLock(w)
    /\ tmpPresent
    /\ snapPresent
    /\ tmpPresent' = FALSE
    /\ snapPresent' = FALSE
    /\ bakPresent' = TRUE
    /\ tmpFlushed' = FALSE
    /\ committedExportResult' = "None"
    /\ pc' = [pc EXCEPT ![w] = "Restoring"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapVersion, durableSnapVersion,
                   committedVersion, parentDirSynced, crashBudget, logBomCount,
                   logFileCreated, batchDepth>>

RestoreBackupSnapshot(w) ==
    /\ pc[w] = "Restoring"
    /\ HoldsAnyLock(w)
    /\ bakPresent
    /\ ~snapPresent
    /\ snapPresent' = TRUE
    /\ bakPresent' = FALSE
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, tmpPresent, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated,
                   batchDepth>>

AppendDailyLog(w) ==
    /\ pc[w] = "CS"
    /\ HoldsAnyLock(w)
    /\ logBomCount' = IF ~logFileCreated /\ logBomCount < 2
                      THEN logBomCount + 1
                      ELSE logBomCount
    /\ logFileCreated' = TRUE
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, tmpPresent, bakPresent,
                   committedExportResult, snapVersion, durableSnapVersion,
                   committedVersion, tmpFlushed, parentDirSynced, crashBudget,
                   batchDepth>>

ReleaseLock(w) ==
    /\ pc[w] = "Done"
    /\ HoldsAnyLock(w)
    /\ parentLockHolder' = IF parentLockHolder = w THEN "None" ELSE parentLockHolder
    /\ tempLockHolder' = IF tempLockHolder = w THEN "None" ELSE tempLockHolder
    /\ batchDepth' = IF GuardSafeBatchExitAndDrain
                     THEN [batchDepth EXCEPT ![w] = 0]
                     ELSE batchDepth
    /\ pc' = [pc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<tempLockFilePresent, parentDirState, snapPresent, tmpPresent,
                   bakPresent, committedExportResult, snapVersion,
                   durableSnapVersion, committedVersion, tmpFlushed,
                   parentDirSynced, crashBudget, logBomCount, logFileCreated>>

PruneExpiredLogsAfterRelease ==
    /\ parentLockHolder = "None"
    /\ logFileCreated
    /\ tempLockFilePresent
    /\ IF GuardNeverPruneTempLock \/ tempLockHolder = "None"
       THEN tempLockFilePresent' = tempLockFilePresent
       ELSE tempLockFilePresent' = FALSE
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, parentDirState,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, durableSnapVersion, committedVersion,
                   tmpFlushed, parentDirSynced, crashBudget, logBomCount,
                   logFileCreated, batchDepth>>

ParentDirRemovedBetweenRuns ==
    /\ parentLockHolder = "None"
    /\ tempLockHolder = "None"
    /\ \A w \in Workers : pc[w] = "Idle"
    /\ parentDirState \in {"Exists", "Blocked"}
    /\ parentDirState' = "Missing"
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, durableSnapVersion, committedVersion,
                   tmpFlushed, parentDirSynced, crashBudget, logBomCount,
                   logFileCreated, batchDepth>>

ParentDirBlockedBetweenRuns ==
    /\ (parentLockHolder = "None" \/ ~GuardNoTempLockFallback)
    /\ parentDirState \in {"Missing", "Exists"}
    /\ parentDirState' = "Blocked"
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, durableSnapVersion, committedVersion,
                   tmpFlushed, parentDirSynced, crashBudget, logBomCount,
                   logFileCreated, batchDepth>>

Next ==
    \/ \E w \in Workers :
        \/ RequestLock(w)
        \/ CreateMissingParentAndAcquire(w)
        \/ AcquireParentLock(w)
        \/ FallbackTempLockWhenBlocked(w)
        \/ StageTempSnapshot(w)
        \/ ColdStartNonAtomicRace(w)
        \/ AtomicReplaceSuccess(w)
        \/ SyncParentDirectory(w)
        \/ AtomicReplaceFailLeavingBackup(w)
        \/ RestoreBackupSnapshot(w)
        \/ AppendDailyLog(w)
        \/ ReleaseLock(w)
    \/ PowerLossCrash
    \/ PruneExpiredLogsAfterRelease
    \/ ParentDirRemovedBetweenRuns
    \/ ParentDirBlockedBetweenRuns

Fairness ==
    /\ \A w \in Workers :
        /\ WF_vars(CreateMissingParentAndAcquire(w))
        /\ WF_vars(AcquireParentLock(w))
        /\ WF_vars(FallbackTempLockWhenBlocked(w))
        /\ WF_vars(StageTempSnapshot(w))
        /\ WF_vars(AtomicReplaceSuccess(w))
        /\ WF_vars(SyncParentDirectory(w))
        /\ WF_vars(RestoreBackupSnapshot(w))
        /\ WF_vars(ReleaseLock(w))

FairnessWithJitter ==
    /\ \A w \in Workers :
        /\ SF_vars(CreateMissingParentAndAcquire(w))
        /\ SF_vars(AcquireParentLock(w))
        /\ SF_vars(FallbackTempLockWhenBlocked(w))
        /\ WF_vars(StageTempSnapshot(w))
        /\ WF_vars(AtomicReplaceSuccess(w))
        /\ WF_vars(SyncParentDirectory(w))
        /\ WF_vars(RestoreBackupSnapshot(w))
        /\ WF_vars(ReleaseLock(w))

Spec == Init /\ [][Next]_vars /\ Fairness

SpecWithJitterFairness == Init /\ [][Next]_vars /\ FairnessWithJitter

MutualExclusion ==
    \A a, b \in Workers :
        (a # b) => ~(pc[a] \in CSStates /\ pc[b] \in CSStates)

NoSplitBrainLockDomain ==
    ~(parentLockHolder # "None" /\ tempLockHolder # "None")

SnapshotNeverLost ==
    snapPresent \/ bakPresent

CommittedSnapshotNeverReportsFailure ==
    committedExportResult # "FalseFailure"

CommittedSnapshotSurvivesPowerLoss ==
    (committedExportResult = "Success") =>
        (snapVersion >= committedVersion /\ durableSnapVersion >= committedVersion)

SingleBomOnDailyLog ==
    logBomCount <= 1

ActiveLockNeverPruned ==
    tempLockHolder # "None" => tempLockFilePresent = TRUE

BatchDepthCleanWhenIdle ==
    \A w \in Workers : pc[w] = "Idle" => batchDepth[w] = 0

SystemLockProgress ==
    (\E w \in Workers : pc[w] = "Acquiring") ~>
        ((\E w \in Workers : pc[w] = "Done" \/ (parentDirState = "Blocked" /\ pc[w] = "Idle"))
         \/ (crashBudget = 0 /\ \A w \in Workers : pc[w] = "Idle"))

HolderAlwaysReleases ==
    \A w \in Workers : (pc[w] = "CS") ~> (pc[w] = "Idle")

NoWorkerStarvation ==
    \A w \in Workers : (pc[w] = "Acquiring") ~>
        (pc[w] = "CS" \/ (parentDirState = "Blocked" /\ pc[w] = "Idle") \/ (crashBudget = 0 /\ pc[w] = "Idle"))

NotW1DoneW2AcquiringWitness ==
    ~(pc["w1"] = "Done" /\ pc["w2"] = "Acquiring")

NotW2DoneW1AcquiringWitness ==
    ~(pc["w2"] = "Done" /\ pc["w1"] = "Acquiring")

NotPostRenamePowerLossRecoveryWitness ==
    ~(crashBudget = 0 /\ durableSnapVersion >= 1 /\ committedExportResult = "Success")
=============================================================================
