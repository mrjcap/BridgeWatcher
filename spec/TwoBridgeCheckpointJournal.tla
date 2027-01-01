---------------------- MODULE TwoBridgeCheckpointJournal ----------------------
(*
REFINEMENT MAPPING
  TwoBridgeCheckpointJournal models two-bridge alert delivery, primary snapshot
  checkpointing, durable .pending.json fallback journals, in-memory cache
  isolation between separate PendingCheckpointDirectory paths, and journal
  validation/replacement/read-fault durability.

  Variables -> source state:
    primaryPos    -> Poseidonia state in bridge_status.json (BridgeWatcher/Public/Update-BridgeStatus.ps1:L1220-L1270)
    primaryIst    -> Isthmia state in bridge_status.json (BridgeWatcher/Public/Update-BridgeStatus.ps1:L1220-L1270)
    primaryStamp  -> SHA-256 stamp computed by Get-BridgeSnapshotFileStamp (Update-BridgeStatus.ps1:L87-L105)
    journalDirA   -> Durable .pending.json under PendingDir A (Update-BridgeStatus.ps1:L474-L585)
    memCache      -> $script:PendingCheckpointBySnapshot bounded cache (Update-BridgeStatus.ps1:L675-L691)
    deliveredPos  -> Delivered Pushover alerts for Poseidonia in current epoch (0..2 to detect duplicates!)
    deliveredIst  -> Delivered Pushover alerts for Isthmia in current epoch (0..2 to detect duplicates!)
    snapReadable  -> Whether primary bridge_status.json can currently be read for stamping (Update-BridgeStatus.ps1:L97)

  Atomic actions -> source ranges:
    DeliverPosAndPersist          -> Update-BridgeStatus.ps1:L1211-L1237 (primary export succeeds)
    DeliverPosAndJournalFallback  -> Update-BridgeStatus.ps1:L675-L691 (primary export fails, saves pending journal)
    DeliverIstAndPersist          -> Update-BridgeStatus.ps1:L1211-L1237
    QuietPollMissingIsthmia       -> Update-BridgeStatus.ps1:L1253-L1269 (0 notifications, partial current state)
    FlushPendingToPrimary         -> Update-BridgeStatus.ps1:L1220-L1269
    UpdateJournalNonAtomicCrash   -> Update-BridgeStatus.ps1:L518 (Move-Item -Force delete-then-move window)
    WorkerRestartAndReload        -> Update-BridgeStatus.ps1:L551-L585, L738-L774
    EvictMemorySimulateRestart    -> Process restart clearing $script:PendingCheckpointBySnapshot
    ExternalPrimaryAdvance        -> Concurrent or external write advancing primaryStamp
    TransientJournalReadFault     -> Update-BridgeStatus.ps1:L568-L578 (IOException during journal read)
    GuardDiscardStaleJournal      -> Update-BridgeStatus.ps1:L368-L388, L575-L577
    ToggleSnapReadable            -> Primary snapshot lock/read availability toggle
    ResetEpoch                    -> Quiescent epoch reset

  External boundary assumptions:
    - Primary snapshot SHA-256 stamp collisions are excluded; exact .NET IO/ACL behavior verified in spec/verify.mjs --prove-claims.
    - No vacuous deliveredPos = 0 guard is used: Deliver* checks ONLY EffectivePosFor("DirA") = "Closed".
*)
EXTENDS Integers

CONSTANTS
    MaxCacheCap,
    MaxStamp,
    GuardSafeStampRead,
    GuardStrictStampScalar,
    GuardAtomicJournalReplace,
    GuardPreserveMissingBridge,
    GuardPreserveJournalOnReadIo

VARIABLES
    primaryPos,
    primaryIst,
    primaryStamp,
    journalDirA,
    memCache,
    deliveredPos,
    deliveredIst,
    snapReadable

vars == <<primaryPos, primaryIst, primaryStamp, journalDirA, memCache,
          deliveredPos, deliveredIst, snapReadable>>

BridgeVals == {"Closed", "Open"}
Dirs == {"DirA", "DirB"}
Stamps == 0..MaxStamp
JournalStamps == {"0", "1", "2", "3", "ArrayEmpty"}
JournalStates == [present : BOOLEAN, valid : BOOLEAN, stamp : JournalStamps,
                  pos : BridgeVals, ist : BridgeVals, jStamp : 0..2]

ToJStamp(s) == IF s = 0 THEN "0" ELSE IF s = 1 THEN "1" ELSE IF s = 2 THEN "2" ELSE "3"

StampMatches(jStampStr, curStamp) ==
    \/ jStampStr = ToJStamp(curStamp)
    \/ (jStampStr = "ArrayEmpty" /\ ~GuardStrictStampScalar)

EffectivePosFor(d) ==
    IF d # "DirA"
    THEN primaryPos
    ELSE IF memCache.present /\ memCache.dir = d /\ memCache.stamp = primaryStamp
            /\ (~journalDirA.present \/ journalDirA.jStamp = memCache.jStamp \/ ~journalDirA.valid)
         THEN memCache.pos
         ELSE IF journalDirA.present /\ journalDirA.valid /\ StampMatches(journalDirA.stamp, primaryStamp)
              THEN journalDirA.pos
              ELSE primaryPos

EffectiveIstFor(d) ==
    IF d # "DirA"
    THEN primaryIst
    ELSE IF memCache.present /\ memCache.dir = d /\ memCache.stamp = primaryStamp
            /\ (~journalDirA.present \/ journalDirA.jStamp = memCache.jStamp \/ ~journalDirA.valid)
         THEN memCache.ist
         ELSE IF journalDirA.present /\ journalDirA.valid /\ StampMatches(journalDirA.stamp, primaryStamp)
              THEN journalDirA.ist
              ELSE primaryIst

TypeOK ==
    /\ primaryPos \in BridgeVals
    /\ primaryIst \in BridgeVals
    /\ primaryStamp \in Stamps
    /\ journalDirA \in JournalStates
    /\ memCache \in [present : BOOLEAN, dir : Dirs, stamp : Stamps,
                     jStamp : 0..2, pos : BridgeVals, ist : BridgeVals,
                     entries : 0..MaxCacheCap]
    /\ deliveredPos \in 0..2
    /\ deliveredIst \in 0..2
    /\ snapReadable \in BOOLEAN

EmptyJournal == [present |-> FALSE, valid |-> FALSE, stamp |-> "0",
                 pos |-> "Closed", ist |-> "Closed", jStamp |-> 0]

Init ==
    /\ primaryPos = "Closed"
    /\ primaryIst = "Closed"
    /\ primaryStamp = 0
    /\ journalDirA = EmptyJournal
    /\ memCache = [present |-> FALSE, dir |-> "DirA", stamp |-> 0,
                   jStamp |-> 0, pos |-> "Closed", ist |-> "Closed", entries |-> 0]
    /\ deliveredPos = 0
    /\ deliveredIst = 0
    /\ snapReadable = TRUE

ToggleSnapReadable ==
    /\ snapReadable' = ~snapReadable
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA, memCache,
                   deliveredPos, deliveredIst>>

DeliverPosAndPersist ==
    /\ EffectivePosFor("DirA") = "Closed"
    /\ deliveredPos < 2
    /\ primaryStamp < MaxStamp
    /\ deliveredPos' = deliveredPos + 1
    /\ primaryPos' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryIst, deliveredIst, snapReadable>>

DeliverPosAndJournalFallback ==
    /\ EffectivePosFor("DirA") = "Closed"
    /\ deliveredPos < 2
    /\ deliveredPos' = deliveredPos + 1
    /\ IF ~snapReadable /\ ~GuardSafeStampRead
       THEN /\ journalDirA' = EmptyJournal
            /\ memCache' = memCache
       ELSE LET nextJ == [present |-> TRUE, valid |-> TRUE,
                          stamp |-> ToJStamp(primaryStamp),
                          pos |-> "Open", ist |-> EffectiveIstFor("DirA"), jStamp |-> 1]
                nextEntries == IF memCache.entries >= MaxCacheCap THEN 1 ELSE memCache.entries + 1
            IN /\ journalDirA' = nextJ
               /\ memCache' = [present |-> TRUE, dir |-> "DirA", stamp |-> primaryStamp,
                               jStamp |-> 1, pos |-> "Open", ist |-> EffectiveIstFor("DirA"),
                               entries |-> nextEntries]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, deliveredIst, snapReadable>>

UpdateJournalNonAtomicCrash ==
    /\ journalDirA.present
    /\ IF GuardAtomicJournalReplace
       THEN /\ journalDirA' = journalDirA
            /\ memCache' = memCache
       ELSE /\ journalDirA' = EmptyJournal
            /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, deliveredPos, deliveredIst, snapReadable>>

DeliverIstAndPersist ==
    /\ EffectiveIstFor("DirA") = "Closed"
    /\ deliveredIst < 2
    /\ primaryStamp < MaxStamp
    /\ deliveredIst' = deliveredIst + 1
    /\ primaryPos' = EffectivePosFor("DirA")
    /\ primaryIst' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<deliveredPos, snapReadable>>

QuietPollMissingIsthmia ==
    /\ primaryIst = "Open"
    /\ ~journalDirA.present
    /\ primaryIst' = IF GuardPreserveMissingBridge THEN primaryIst ELSE "Closed"
    /\ UNCHANGED <<primaryPos, primaryStamp, journalDirA, memCache,
                   deliveredPos, deliveredIst, snapReadable>>

FlushPendingToPrimary ==
    /\ (EffectivePosFor("DirA") = "Open" /\ primaryPos = "Closed")
       \/ (EffectiveIstFor("DirA") = "Open" /\ primaryIst = "Closed")
    /\ primaryStamp < MaxStamp
    /\ primaryPos' = EffectivePosFor("DirA")
    /\ primaryIst' = EffectiveIstFor("DirA")
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<deliveredPos, deliveredIst, snapReadable>>

WorkerRestartAndReload ==
    /\ journalDirA.present
    /\ journalDirA.valid
    /\ StampMatches(journalDirA.stamp, primaryStamp)
    /\ (~memCache.present \/ memCache.dir # "DirA" \/ memCache.jStamp # journalDirA.jStamp)
    /\ LET nextEntries == IF memCache.entries >= MaxCacheCap THEN 1 ELSE memCache.entries + 1
       IN memCache' = [present |-> TRUE, dir |-> "DirA", stamp |-> primaryStamp,
                       jStamp |-> journalDirA.jStamp, pos |-> journalDirA.pos,
                       ist |-> journalDirA.ist, entries |-> nextEntries]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA,
                   deliveredPos, deliveredIst, snapReadable>>

EvictMemorySimulateRestart ==
    /\ memCache.present
    /\ journalDirA.present
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA,
                   deliveredPos, deliveredIst, snapReadable>>

TransientJournalReadFault ==
    /\ journalDirA.present
    /\ journalDirA.valid
    /\ IF GuardPreserveJournalOnReadIo
       THEN /\ journalDirA' = journalDirA
            /\ memCache' = memCache
       ELSE /\ journalDirA' = EmptyJournal
            /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp,
                   deliveredPos, deliveredIst, snapReadable>>

ExternalPrimaryAdvance ==
    /\ journalDirA.present
    /\ StampMatches(journalDirA.stamp, primaryStamp)
    /\ primaryPos = "Closed"
    /\ primaryStamp < MaxStamp
    /\ primaryPos' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ UNCHANGED <<primaryIst, journalDirA, memCache,
                   deliveredPos, deliveredIst, snapReadable>>

ReceiveForgedArrayStampJournal ==
    /\ ~journalDirA.present
    /\ primaryPos = "Open"
    /\ primaryStamp > 0
    /\ journalDirA' = [present |-> TRUE, valid |-> TRUE, stamp |-> "ArrayEmpty",
                       pos |-> "Closed", ist |-> primaryIst, jStamp |-> 1]
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp,
                   deliveredPos, deliveredIst, snapReadable>>

GuardDiscardStaleJournal ==
    /\ journalDirA.present
    /\ (~journalDirA.valid \/ ~StampMatches(journalDirA.stamp, primaryStamp))
    /\ journalDirA' = EmptyJournal
    /\ memCache' = IF memCache.present /\ memCache.stamp # primaryStamp
                   THEN [memCache EXCEPT !.present = FALSE, !.entries = 0]
                   ELSE memCache
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp,
                   deliveredPos, deliveredIst, snapReadable>>

ResetEpoch ==
    /\ primaryPos = "Open"
    /\ primaryIst = "Open"
    /\ ~journalDirA.present
    /\ primaryPos' = "Closed"
    /\ primaryIst' = "Closed"
    /\ primaryStamp' = 0
    /\ memCache' = [present |-> FALSE, dir |-> "DirA", stamp |-> 0,
                    jStamp |-> 0, pos |-> "Closed", ist |-> "Closed", entries |-> 0]
    /\ deliveredPos' = 0
    /\ deliveredIst' = 0
    /\ snapReadable' = TRUE
    /\ UNCHANGED <<journalDirA>>

Next ==
    \/ ToggleSnapReadable
    \/ DeliverPosAndPersist
    \/ DeliverPosAndJournalFallback
    \/ UpdateJournalNonAtomicCrash
    \/ DeliverIstAndPersist
    \/ QuietPollMissingIsthmia
    \/ FlushPendingToPrimary
    \/ WorkerRestartAndReload
    \/ EvictMemorySimulateRestart
    \/ TransientJournalReadFault
    \/ ExternalPrimaryAdvance
    \/ ReceiveForgedArrayStampJournal
    \/ GuardDiscardStaleJournal
    \/ ResetEpoch

Fairness ==
    /\ WF_vars(DeliverPosAndPersist)
    /\ WF_vars(DeliverIstAndPersist)
    /\ WF_vars(FlushPendingToPrimary)
    /\ WF_vars(GuardDiscardStaleJournal)
    /\ WF_vars(WorkerRestartAndReload)

Spec == Init /\ [][Next]_vars /\ Fairness

NoDuplicateBridgeAlert ==
    /\ deliveredPos <= 1
    /\ deliveredIst <= 1

PendingCacheBounded ==
    memCache.entries <= MaxCacheCap

NoCrossDirCachePoisoning ==
    (memCache.present /\ memCache.dir = "DirA") =>
        (EffectivePosFor("DirB") = primaryPos /\ EffectiveIstFor("DirB") = primaryIst)

PrimaryNeverExceedsDelivered ==
    /\ (primaryPos = "Open" => deliveredPos >= 1)
    /\ (primaryIst = "Open" => deliveredIst >= 1)

EventuallyConverges ==
    (primaryPos = "Closed" /\ primaryIst = "Closed") ~>
        (primaryPos = "Open" /\ primaryIst = "Open")

NotPosDeliveredIstPendingWitness ==
    ~(deliveredPos = 1 /\ deliveredIst = 0)

NotBothBridgesOpenDeliveredWitness ==
    ~(primaryPos = "Open" /\ primaryIst = "Open" /\ deliveredPos = 1 /\ deliveredIst = 1)
=============================================================================
