---------------------- MODULE CrossModuleComposition ----------------------
(*
REFINEMENT MAPPING
  CrossModuleComposition couples three real cross-boundary edges across
  BridgeWatcher's lifecycle, notification, checkpointing, locking, logging,
  and daemon monitor subsystems:

    Edge 1 (Pushover -> Pending Journal -> Locked Snapshot):
      Invoke-BridgeDiffEventDelivery succeeds -> Export-BridgeStatusJson fails
      because primary snapshot is locked/unreadable -> Save-BridgePendingSnapshot
      calls Get-BridgeSnapshotFileStamp (Update-BridgeStatus.ps1:L87-L105, L675-L691).

    Edge 2 (Permanent OCR Failure -> Lifecycle Hash Reset -> Monitor Circuit Breaker):
      ClosedSchedule hits permanent OCR failure (401/403/unparseable) ->
      Invoke-BridgeClosedNotification clears ImageHash -> Invoke-BridgeStatusComparison
      re-triggers Vision on unchanged image while Update-BridgeStatus returns OK ->
      Get-BridgeStatusMonitor resets consecutiveFailures = 0 (Invoke-BridgeClosedNotification.ps1:L185-L239,
      Invoke-BridgeStatusComparison.ps1:L368-L390, Get-BridgeStatusMonitor.ps1:L311-L314).

    Edge 3 (Snapshot Lock finally -> Log Batch Exit -> Memory Durability):
      Update-BridgeStatus calls Enter-BridgeLogBatch before try, acquires lock,
      and runs $lockStream.Dispose() BEFORE Exit-BridgeLogBatch in finally ->
      Dispose IOException leaves batchDepth stuck at >= 1 across future polls
      (Update-BridgeStatus.ps1:L1176-L1279, Write-BridgeLog.ps1:L28-L30, L150-L157).

  Variables -> source state:
    pollPhase             -> Orchestrator phase in Update-BridgeStatus
    bridgeStatus          -> Current bridge status ("Open", "ClosedSchedule", "ClosedMaint")
    imageHash             -> Saved ImageHash ("None", "H1")
    ocrOutcome            -> OCR result ("None", "PermFailed")
    ocrCalls              -> Cumulative paid Vision calls for unchanged H1 (0..2)
    deliveredAlerts       -> Pushover alerts delivered for current closure (0..2)
    journalSaved          -> Whether pending checkpoint journal/cache recorded delivery
    snapLocked            -> Primary snapshot read/write lock fault active
    lockHeld              -> Snapshot lock currently held
    batchDepth            -> $script:BridgeLogBatchDepth (0..2)
    consecutiveFailures   -> Get-BridgeStatusMonitor consecutive failure count (0..2)
    monitorState          -> Monitor loop state ("Running", "Halted")

  External boundary assumptions:
    - Real Windows/POSIX FileStream.Dispose() I/O failure timing is abstracted as LockDisposeFault.
*)
EXTENDS Integers

CONSTANTS
    EdgeSafeStampOnLockFail,
    EdgeStopPermanentOcrMonitorLoop,
    EdgeSafeBatchExitOnLockDispose,
    MaxOcrCap,
    MaxAlertCap

VARIABLES
    pollPhase,
    bridgeStatus,
    imageHash,
    ocrOutcome,
    ocrCalls,
    deliveredAlerts,
    journalSaved,
    snapLocked,
    lockHeld,
    batchDepth,
    consecutiveFailures,
    monitorState

vars == <<pollPhase, bridgeStatus, imageHash, ocrOutcome, ocrCalls,
          deliveredAlerts, journalSaved, snapLocked, lockHeld, batchDepth,
          consecutiveFailures, monitorState>>

Phases == {"Idle", "InPoll", "AfterAlert", "AfterOcrFail", "Exiting"}
Statuses == {"Open", "ClosedSchedule", "ClosedMaint"}
Hashes == {"None", "H1"}
OcrStates == {"None", "PermFailed"}
MonitorStates == {"Running", "Halted"}

LOCAL Bsl == INSTANCE BridgeStatusLifecycle WITH
    MaxConfirmPolls <- 2,
    MaxFaults <- 2,
    GuardShiftInvalidDst <- TRUE,
    GuardRejectUnknownOverwrite <- TRUE,
    GuardStopPermanentOcrLoop <- EdgeStopPermanentOcrMonitorLoop,
    GuardPermanentlyClosedPriority <- TRUE,
    GuardParseSecondsInTo <- TRUE,
    fallbackHash <- IF ocrOutcome = "PermFailed" THEN "H1" ELSE "None",
    ocrCallsForHash <- ocrCalls,
    scheduleBound <- IF bridgeStatus = "ClosedSchedule" THEN "Active" ELSE "None",
    hasSecondsInTo <- FALSE,
    minToGuard <- (bridgeStatus = "ClosedSchedule"),
    openConfirmCount <- 0,
    strayImage <- FALSE,
    bothIconsPresent <- FALSE,
    faultBudget <- 1

LOCAL Jnl == INSTANCE TwoBridgeCheckpointJournal WITH
    MaxCacheCap <- 2,
    MaxStamp <- 2,
    GuardSafeStampRead <- EdgeSafeStampOnLockFail,
    GuardStrictStampScalar <- TRUE,
    GuardAtomicJournalReplace <- TRUE,
    GuardPreserveMissingBridge <- TRUE,
    GuardPreserveJournalOnReadIo <- TRUE,
    primaryPos <- IF bridgeStatus = "Open" THEN "Closed" ELSE "Open",
    primaryIst <- "Open",
    primaryStamp <- 0,
    journalDirA <- [present |-> journalSaved, valid |-> journalSaved, stamp |-> "0",
                    pos |-> IF journalSaved THEN "Open" ELSE "Closed", ist |-> "Open", jStamp |-> 1],
    memCache <- [present |-> journalSaved, dir |-> "DirA", stamp |-> 0,
                 jStamp |-> 1, pos |-> IF journalSaved THEN "Open" ELSE "Closed", ist |-> "Open",
                 entries |-> IF journalSaved THEN 1 ELSE 0],
    deliveredPos <- deliveredAlerts,
    deliveredIst <- 1,
    snapReadable <- ~snapLocked

TypeOK ==
    /\ pollPhase \in Phases
    /\ bridgeStatus \in Statuses
    /\ imageHash \in Hashes
    /\ ocrOutcome \in OcrStates
    /\ ocrCalls \in 0..MaxOcrCap
    /\ deliveredAlerts \in 0..MaxAlertCap
    /\ journalSaved \in BOOLEAN
    /\ snapLocked \in BOOLEAN
    /\ lockHeld \in BOOLEAN
    /\ batchDepth \in 0..2
    /\ consecutiveFailures \in 0..2
    /\ monitorState \in MonitorStates

Init ==
    /\ pollPhase = "Idle"
    /\ bridgeStatus = "Open"
    /\ imageHash = "None"
    /\ ocrOutcome = "None"
    /\ ocrCalls = 0
    /\ deliveredAlerts = 0
    /\ journalSaved = FALSE
    /\ snapLocked = FALSE
    /\ lockHeld = FALSE
    /\ batchDepth = 0
    /\ consecutiveFailures = 0
    /\ monitorState = "Running"

BeginPoll ==
    /\ pollPhase = "Idle"
    /\ monitorState = "Running"
    /\ pollPhase' = "InPoll"
    /\ lockHeld' = TRUE
    /\ batchDepth' = IF batchDepth < 2 THEN batchDepth + 1 ELSE 2
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, snapLocked,
                   consecutiveFailures, monitorState>>

ToggleSnapLocked ==
    /\ pollPhase \in {"Idle", "InPoll"}
    /\ snapLocked' = ~snapLocked
    /\ UNCHANGED <<pollPhase, bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, lockHeld, batchDepth,
                   consecutiveFailures, monitorState>>

DeliverClosureAlert ==
    /\ pollPhase = "InPoll"
    /\ bridgeStatus = "Open"
    /\ ~journalSaved
    /\ deliveredAlerts < MaxAlertCap
    /\ deliveredAlerts' = deliveredAlerts + 1
    /\ pollPhase' = "AfterAlert"
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls, journalSaved,
                   snapLocked, lockHeld, batchDepth, consecutiveFailures, monitorState>>

PersistAfterAlert ==
    /\ pollPhase = "AfterAlert"
    /\ IF snapLocked
       THEN IF EdgeSafeStampOnLockFail
            THEN /\ journalSaved' = TRUE
                 /\ bridgeStatus' = "ClosedMaint"
            ELSE /\ journalSaved' = FALSE
                 /\ bridgeStatus' = "Open"
       ELSE /\ journalSaved' = FALSE
            /\ bridgeStatus' = "ClosedMaint"
    /\ pollPhase' = "Exiting"
    /\ UNCHANGED <<imageHash, ocrOutcome, ocrCalls, deliveredAlerts, snapLocked,
                   lockHeld, batchDepth, consecutiveFailures, monitorState>>

TriggerPermanentOcrFailure ==
    /\ pollPhase = "InPoll"
    /\ (bridgeStatus = "Open" \/ (bridgeStatus = "ClosedSchedule" /\ imageHash = "None"))
    /\ ocrCalls < MaxOcrCap
    /\ ocrCalls' = ocrCalls + 1
    /\ ocrOutcome' = "PermFailed"
    /\ bridgeStatus' = "ClosedSchedule"
    /\ imageHash' = IF EdgeStopPermanentOcrMonitorLoop THEN "H1" ELSE "None"
    /\ pollPhase' = "AfterOcrFail"
    /\ UNCHANGED <<deliveredAlerts, journalSaved, snapLocked, lockHeld,
                   batchDepth, consecutiveFailures, monitorState>>

CompleteOcrFailPoll ==
    /\ pollPhase = "AfterOcrFail"
    /\ IF EdgeStopPermanentOcrMonitorLoop
       THEN /\ consecutiveFailures' = IF consecutiveFailures < 2 THEN consecutiveFailures + 1 ELSE 2
            /\ monitorState' = "Halted"
       ELSE /\ consecutiveFailures' = 0
            /\ monitorState' = "Running"
    /\ pollPhase' = "Exiting"
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, snapLocked, lockHeld, batchDepth>>

FinishPollClean ==
    /\ pollPhase = "Exiting"
    /\ lockHeld' = FALSE
    /\ batchDepth' = IF batchDepth > 0 THEN batchDepth - 1 ELSE 0
    /\ pollPhase' = "Idle"
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, snapLocked,
                   consecutiveFailures, monitorState>>

FinishPollDisposeFault ==
    /\ pollPhase = "Exiting"
    /\ lockHeld' = FALSE
    /\ batchDepth' = IF EdgeSafeBatchExitOnLockDispose
                     THEN (IF batchDepth > 0 THEN batchDepth - 1 ELSE 0)
                     ELSE batchDepth
    /\ pollPhase' = "Idle"
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, snapLocked,
                   consecutiveFailures, monitorState>>

ResetComposition ==
    /\ pollPhase = "Idle"
    /\ (bridgeStatus # "Open" \/ monitorState = "Halted" \/ batchDepth > 0)
    /\ bridgeStatus' = "Open"
    /\ imageHash' = "None"
    /\ ocrOutcome' = "None"
    /\ ocrCalls' = 0
    /\ deliveredAlerts' = 0
    /\ journalSaved' = FALSE
    /\ snapLocked' = FALSE
    /\ lockHeld' = FALSE
    /\ batchDepth' = 0
    /\ consecutiveFailures' = 0
    /\ monitorState' = "Running"
    /\ UNCHANGED <<pollPhase>>

CompleteQuietPoll ==
    /\ pollPhase = "InPoll"
    /\ bridgeStatus # "Open"
    /\ ~(bridgeStatus = "ClosedSchedule" /\ imageHash = "None")
    /\ pollPhase' = "Exiting"
    /\ UNCHANGED <<bridgeStatus, imageHash, ocrOutcome, ocrCalls,
                   deliveredAlerts, journalSaved, snapLocked, lockHeld,
                   batchDepth, consecutiveFailures, monitorState>>

Next ==
    \/ BeginPoll
    \/ ToggleSnapLocked
    \/ DeliverClosureAlert
    \/ PersistAfterAlert
    \/ TriggerPermanentOcrFailure
    \/ CompleteOcrFailPoll
    \/ CompleteQuietPoll
    \/ FinishPollClean
    \/ FinishPollDisposeFault
    \/ ResetComposition

Fairness ==
    /\ WF_vars(BeginPoll)
    /\ WF_vars(DeliverClosureAlert)
    /\ WF_vars(TriggerPermanentOcrFailure)
    /\ WF_vars(PersistAfterAlert)
    /\ WF_vars(CompleteOcrFailPoll)
    /\ WF_vars(CompleteQuietPoll)
    /\ WF_vars(FinishPollClean)
    /\ WF_vars(ResetComposition)

Spec == Init /\ [][Next]_vars /\ Fairness

NoDuplicateAlertAcrossLockFault ==
    Jnl!NoDuplicateBridgeAlert

NoPermanentOcrQuotaLoop ==
    Bsl!NoUnboundedPermanentOcrRetry

PermanentOcrHaltsMonitor ==
    (pollPhase = "Idle" /\ ocrOutcome = "PermFailed") => (monitorState = "Halted")

NoLeakedLogBatchDepth ==
    pollPhase = "Idle" => batchDepth = 0

PollEventuallyReturnsIdle ==
    (pollPhase # "Idle") ~> (pollPhase = "Idle")

NotJournalSavedUnderLockFaultWitness ==
    ~(journalSaved = TRUE /\ snapLocked = TRUE)

NotMonitorHaltedOnPermOcrWitness ==
    ~(ocrOutcome = "PermFailed" /\ monitorState = "Halted")
=============================================================================
