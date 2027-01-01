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
    logBomCount           -> Number of UTF-8 BOMs written to daily log file (0..2)
    logFileCreated        -> Whether today's daily log file already has non-empty content
    batchDepth            -> $script:BridgeLogBatchDepth per worker poll (Write-BridgeLog.ps1:L28-L30, Update-BridgeStatus.ps1:L1176-L1279)

  Atomic actions -> source ranges:
    RequestLock                    -> Wait-BridgePathLock entry (Write-BridgeLog.ps1:L321)
    CreateMissingParentAndAcquire  -> Directory.CreateDirectory + File.Open (Write-BridgeLog.ps1:L280-L347)
    AcquireParentLock              -> Parent lock acquisition (Write-BridgeLog.ps1:L342-L347)
    FallbackTempLockWhenBlocked    -> Silent fallback to GetTempPath() (Write-BridgeLog.ps1:L282-L305)
    StageTempSnapshot              -> Write-BridgeTempFile (Export-BridgeStatusJson.ps1:L182)
    ColdStartNonAtomicRace         -> Check-then-Move-Item -Force delete window (Export-BridgeStatusJson.ps1:L183-L188)
    AtomicReplaceSuccess           -> File.Move(..., $true) / File.Replace + File.Delete(.bak) (Export-BridgeStatusJson.ps1:L184-L196)
    AtomicReplaceFailLeavingBackup -> File.Replace failure leaving backup (Export-BridgeStatusJson.ps1:L184, L196-L205)
    RestoreBackupSnapshot          -> Backup restore in finally (Export-BridgeStatusJson.ps1:L198-L205)
    AppendDailyLog                 -> Add-BridgeLogLine (Write-BridgeLog.ps1:L249-L252)
    ReleaseLock                    -> $lockStream.Dispose() + Exit-BridgeLogBatch (Update-BridgeStatus.ps1:L1274-L1279)
    PruneExpiredLogsAfterRelease   -> Remove-BridgeExpiredLogFile after lock release (Write-BridgeLog.ps1:L140, L391-L397, L554)
    ParentDirRemovedBetweenRuns    -> External directory removal
    ParentDirBlockedBetweenRuns    -> External directory permission/mount fault

  External boundary assumptions:
    - Real Linux ext4/XFS power-loss directory fsync semantics cannot be executed inside TLC or Windows;
      reported explicitly as a verification boundary.
    - CrossProcessLockingAndLogs.cfg uses weak fairness (WF_vars) for SystemLockProgress and HolderAlwaysReleases.
      CrossProcessLockingFairness.cfg intentionally uses strong fairness (SF_vars) under SpecWithJitterFairness
      to model Wait-BridgePathLock's randomized retry jitter (Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 40))
      when checking per-worker NoWorkerStarvation.
*)
EXTENDS Integers

CONSTANTS
    GuardNoTempLockFallback,
    GuardNeverPruneTempLock,
    GuardAtomicColdStartMove,
    GuardSafeBackupDelete,
    GuardSafeBatchExitAndDrain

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
    logBomCount,
    logFileCreated,
    batchDepth

vars == <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
          parentDirState, snapPresent, tmpPresent, bakPresent,
          committedExportResult, snapVersion, logBomCount, logFileCreated,
          batchDepth>>

Workers == {"w1", "w2"}
PCs == {"Idle", "Acquiring", "CS", "WritingTmp", "Restoring", "Done"}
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
    /\ logBomCount = 0
    /\ logFileCreated = FALSE
    /\ batchDepth = [w \in Workers |-> 0]

RequestLock(w) ==
    /\ pc[w] = "Idle"
    /\ pc' = [pc EXCEPT ![w] = "Acquiring"]
    /\ batchDepth' = [batchDepth EXCEPT ![w] = 1]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, tmpPresent, bakPresent,
                   committedExportResult, snapVersion, logBomCount, logFileCreated>>

CreateMissingParentAndAcquire(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Missing"
    /\ parentLockHolder = "None"
    /\ parentDirState' = "Exists"
    /\ parentLockHolder' = w
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ UNCHANGED <<tempLockHolder, tempLockFilePresent, snapPresent, tmpPresent,
                   bakPresent, committedExportResult, snapVersion, logBomCount,
                   logFileCreated, batchDepth>>

AcquireParentLock(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Exists"
    /\ parentLockHolder = "None"
    /\ parentLockHolder' = w
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ UNCHANGED <<tempLockHolder, tempLockFilePresent, parentDirState, snapPresent,
                   tmpPresent, bakPresent, committedExportResult, snapVersion,
                   logBomCount, logFileCreated, batchDepth>>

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
                   bakPresent, committedExportResult, snapVersion, logBomCount,
                   logFileCreated>>

StageTempSnapshot(w) ==
    /\ pc[w] = "CS"
    /\ HoldsAnyLock(w)
    /\ ~tmpPresent
    /\ ~bakPresent
    /\ tmpPresent' = TRUE
    /\ committedExportResult' = "None"
    /\ pc' = [pc EXCEPT ![w] = "WritingTmp"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapPresent, bakPresent, snapVersion,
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
                   logBomCount, logFileCreated, batchDepth>>

AtomicReplaceSuccess(w) ==
    /\ pc[w] = "WritingTmp"
    /\ HoldsAnyLock(w)
    /\ tmpPresent
    /\ tmpPresent' = FALSE
    /\ snapPresent' = TRUE
    /\ bakPresent' = FALSE
    /\ snapVersion' = IF snapVersion < 2 THEN snapVersion + 1 ELSE 2
    /\ committedExportResult' = IF GuardSafeBackupDelete THEN "Success" ELSE "FalseFailure"
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, logBomCount, logFileCreated, batchDepth>>

AtomicReplaceFailLeavingBackup(w) ==
    /\ pc[w] = "WritingTmp"
    /\ HoldsAnyLock(w)
    /\ tmpPresent
    /\ snapPresent
    /\ tmpPresent' = FALSE
    /\ snapPresent' = FALSE
    /\ bakPresent' = TRUE
    /\ committedExportResult' = "None"
    /\ pc' = [pc EXCEPT ![w] = "Restoring"]
    /\ UNCHANGED <<parentLockHolder, tempLockHolder, tempLockFilePresent,
                   parentDirState, snapVersion, logBomCount, logFileCreated, batchDepth>>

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
                   logBomCount, logFileCreated, batchDepth>>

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
                   committedExportResult, snapVersion, batchDepth>>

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
                   bakPresent, committedExportResult, snapVersion, logBomCount,
                   logFileCreated>>

PruneExpiredLogsAfterRelease ==
    /\ parentLockHolder = "None"
    /\ logFileCreated
    /\ tempLockFilePresent
    /\ IF GuardNeverPruneTempLock \/ tempLockHolder = "None"
       THEN tempLockFilePresent' = tempLockFilePresent
       ELSE tempLockFilePresent' = FALSE
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, parentDirState,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, logBomCount, logFileCreated, batchDepth>>

ParentDirRemovedBetweenRuns ==
    /\ parentLockHolder = "None"
    /\ tempLockHolder = "None"
    /\ \A w \in Workers : pc[w] = "Idle"
    /\ parentDirState \in {"Exists", "Blocked"}
    /\ parentDirState' = "Missing"
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, logBomCount, logFileCreated, batchDepth>>

ParentDirBlockedBetweenRuns ==
    /\ (parentLockHolder = "None" \/ ~GuardNoTempLockFallback)
    /\ parentDirState \in {"Missing", "Exists"}
    /\ parentDirState' = "Blocked"
    /\ UNCHANGED <<pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
                   snapPresent, tmpPresent, bakPresent, committedExportResult,
                   snapVersion, logBomCount, logFileCreated, batchDepth>>

Next ==
    \/ \E w \in Workers :
        \/ RequestLock(w)
        \/ CreateMissingParentAndAcquire(w)
        \/ AcquireParentLock(w)
        \/ FallbackTempLockWhenBlocked(w)
        \/ StageTempSnapshot(w)
        \/ ColdStartNonAtomicRace(w)
        \/ AtomicReplaceSuccess(w)
        \/ AtomicReplaceFailLeavingBackup(w)
        \/ RestoreBackupSnapshot(w)
        \/ AppendDailyLog(w)
        \/ ReleaseLock(w)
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
        /\ WF_vars(RestoreBackupSnapshot(w))
        /\ WF_vars(ReleaseLock(w))

FairnessWithJitter ==
    /\ \A w \in Workers :
        /\ SF_vars(CreateMissingParentAndAcquire(w))
        /\ SF_vars(AcquireParentLock(w))
        /\ SF_vars(FallbackTempLockWhenBlocked(w))
        /\ WF_vars(StageTempSnapshot(w))
        /\ WF_vars(AtomicReplaceSuccess(w))
        /\ WF_vars(RestoreBackupSnapshot(w))
        /\ WF_vars(ReleaseLock(w))

Spec == Init /\ [][Next]_vars /\ Fairness

SpecWithJitterFairness == Init /\ [][Next]_vars /\ FairnessWithJitter

MutualExclusion ==
    ~(pc["w1"] \in {"CS", "WritingTmp", "Restoring", "Done"} /\
      pc["w2"] \in {"CS", "WritingTmp", "Restoring", "Done"})

NoSplitBrainLockDomain ==
    ~(parentLockHolder # "None" /\ tempLockHolder # "None")

SnapshotNeverLost ==
    snapPresent \/ bakPresent

CommittedSnapshotNeverReportsFailure ==
    committedExportResult # "FalseFailure"

SingleBomOnDailyLog ==
    logBomCount <= 1

ActiveLockNeverPruned ==
    tempLockHolder # "None" => tempLockFilePresent = TRUE

BatchDepthCleanWhenIdle ==
    \A w \in Workers : pc[w] = "Idle" => batchDepth[w] = 0

SystemLockProgress ==
    (\E w \in Workers : pc[w] = "Acquiring") ~>
        (\E w \in Workers : pc[w] = "Done" \/ (parentDirState = "Blocked" /\ pc[w] = "Idle"))

HolderAlwaysReleases ==
    \A w \in Workers : (pc[w] = "CS") ~> (pc[w] = "Idle")

NoWorkerStarvation ==
    \A w \in Workers : (pc[w] = "Acquiring") ~> (pc[w] = "CS" \/ (parentDirState = "Blocked" /\ pc[w] = "Idle"))

NotW1DoneW2AcquiringWitness ==
    ~(pc["w1"] = "Done" /\ pc["w2"] = "Acquiring")

NotW2DoneW1AcquiringWitness ==
    ~(pc["w2"] = "Done" /\ pc["w1"] = "Acquiring")
=============================================================================
