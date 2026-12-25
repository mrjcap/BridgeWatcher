---------------------- MODULE TwoBridgeCheckpointJournal ----------------------
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS MaxCacheCap, MaxLogLen

VARIABLES
    primaryPos,
    primaryIst,
    primaryStamp,
    journalDirA,
    journalDirB,
    memCache,
    deliveredPos,
    deliveredIst,
    crossDirReadResult,
    eventLog

vars == <<primaryPos, primaryIst, primaryStamp, journalDirA, journalDirB,
          memCache, deliveredPos, deliveredIst, crossDirReadResult, eventLog>>

BridgeVals == {"Closed", "Open"}
Dirs == {"DirA", "DirB"}
Stamps == 0..2
JournalStates == [present : BOOLEAN, valid : BOOLEAN, stamp : Stamps,
                  pos : BridgeVals, ist : BridgeVals, jStamp : 0..2]
Events == {
    "DeliverPos", "DeliverIst", "PersistPrimary",
    "SavePending", "ReloadDurable", "CrossDirReadIsolated",
    "GuardRejectStaleJournal", "ResetEpoch"
}

AppendEvent(e) ==
    IF Len(eventLog) < MaxLogLen
    THEN Append(eventLog, e)
    ELSE Append(Tail(eventLog), e)

JournalOf(d) == IF d = "DirA" THEN journalDirA ELSE journalDirB

EffectivePosFor(d) ==
    LET j == JournalOf(d)
    IN IF memCache.present /\ memCache.dir = d /\ memCache.stamp = primaryStamp
          /\ (~j.present \/ j.jStamp = memCache.jStamp \/ ~j.valid)
       THEN memCache.pos
       ELSE IF j.present /\ j.valid /\ j.stamp = primaryStamp
            THEN j.pos
            ELSE primaryPos

EffectiveIstFor(d) ==
    LET j == JournalOf(d)
    IN IF memCache.present /\ memCache.dir = d /\ memCache.stamp = primaryStamp
          /\ (~j.present \/ j.jStamp = memCache.jStamp \/ ~j.valid)
       THEN memCache.ist
       ELSE IF j.present /\ j.valid /\ j.stamp = primaryStamp
            THEN j.ist
            ELSE primaryIst

TypeOK ==
    /\ primaryPos \in BridgeVals
    /\ primaryIst \in BridgeVals
    /\ primaryStamp \in Stamps
    /\ journalDirA \in JournalStates
    /\ journalDirB \in JournalStates
    /\ memCache \in [present : BOOLEAN, dir : Dirs, stamp : Stamps,
                     jStamp : 0..2, pos : BridgeVals, ist : BridgeVals,
                     entries : 0..MaxCacheCap]
    /\ deliveredPos \in 0..1
    /\ deliveredIst \in 0..1
    /\ crossDirReadResult \in [pos : BridgeVals, ist : BridgeVals]
    /\ eventLog \in Seq(Events)

EmptyJournal == [present |-> FALSE, valid |-> FALSE, stamp |-> 0,
                 pos |-> "Closed", ist |-> "Closed", jStamp |-> 0]

Init ==
    /\ primaryPos = "Closed"
    /\ primaryIst = "Closed"
    /\ primaryStamp = 0
    /\ journalDirA = EmptyJournal
    /\ journalDirB = EmptyJournal
    /\ memCache = [present |-> FALSE, dir |-> "DirA", stamp |-> 0,
                   jStamp |-> 0, pos |-> "Closed", ist |-> "Closed", entries |-> 0]
    /\ deliveredPos = 0
    /\ deliveredIst = 0
    /\ crossDirReadResult = [pos |-> "Closed", ist |-> "Closed"]
    /\ eventLog = << >>

DeliverPosAndPersist ==
    /\ EffectivePosFor("DirA") = "Closed"
    /\ deliveredPos = 0
    /\ primaryStamp < 2
    /\ deliveredPos' = 1
    /\ primaryPos' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ eventLog' = AppendEvent("DeliverPos")
    /\ UNCHANGED <<primaryIst, journalDirB, deliveredIst, crossDirReadResult>>

DeliverPosAndJournalFallback ==
    /\ EffectivePosFor("DirA") = "Closed"
    /\ deliveredPos = 0
    /\ deliveredPos' = 1
    /\ LET nextJ == [present |-> TRUE, valid |-> TRUE, stamp |-> primaryStamp,
                     pos |-> "Open", ist |-> EffectiveIstFor("DirA"), jStamp |-> 1]
           nextEntries == IF memCache.entries >= MaxCacheCap THEN 1 ELSE memCache.entries + 1
       IN /\ journalDirA' = nextJ
          /\ memCache' = [present |-> TRUE, dir |-> "DirA", stamp |-> primaryStamp,
                          jStamp |-> 1, pos |-> "Open", ist |-> EffectiveIstFor("DirA"),
                          entries |-> nextEntries]
    /\ eventLog' = AppendEvent("SavePending")
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirB,
                   deliveredIst, crossDirReadResult>>

DeliverIstAndPersist ==
    /\ EffectiveIstFor("DirA") = "Closed"
    /\ deliveredIst = 0
    /\ primaryStamp < 2
    /\ deliveredIst' = 1
    /\ primaryPos' = EffectivePosFor("DirA")
    /\ primaryIst' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ eventLog' = AppendEvent("DeliverIst")
    /\ UNCHANGED <<journalDirB, deliveredPos, crossDirReadResult>>

FlushPendingToPrimary ==
    /\ (EffectivePosFor("DirA") = "Open" /\ primaryPos = "Closed")
       \/ (EffectiveIstFor("DirA") = "Open" /\ primaryIst = "Closed")
    /\ primaryStamp < 2
    /\ primaryPos' = EffectivePosFor("DirA")
    /\ primaryIst' = EffectiveIstFor("DirA")
    /\ primaryStamp' = primaryStamp + 1
    /\ journalDirA' = EmptyJournal
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ eventLog' = AppendEvent("PersistPrimary")
    /\ UNCHANGED <<journalDirB, deliveredPos, deliveredIst, crossDirReadResult>>

CrossDirReadProbe ==
    /\ memCache.present
    /\ memCache.dir = "DirA"
    /\ ~journalDirB.present
    /\ crossDirReadResult' = [pos |-> EffectivePosFor("DirB"), ist |-> EffectiveIstFor("DirB")]
    /\ eventLog' = AppendEvent("CrossDirReadIsolated")
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA, journalDirB,
                   memCache, deliveredPos, deliveredIst>>

WorkerRestartAndReload ==
    /\ journalDirA.present
    /\ journalDirA.valid
    /\ journalDirA.stamp = primaryStamp
    /\ (~memCache.present \/ memCache.dir # "DirA" \/ memCache.jStamp # journalDirA.jStamp)
    /\ LET nextEntries == IF memCache.entries >= MaxCacheCap THEN 1 ELSE memCache.entries + 1
       IN memCache' = [present |-> TRUE, dir |-> "DirA", stamp |-> primaryStamp,
                       jStamp |-> journalDirA.jStamp, pos |-> journalDirA.pos,
                       ist |-> journalDirA.ist, entries |-> nextEntries]
    /\ eventLog' = AppendEvent("ReloadDurable")
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA, journalDirB,
                   deliveredPos, deliveredIst, crossDirReadResult>>

EvictMemorySimulateRestart ==
    /\ memCache.present
    /\ journalDirA.present
    /\ memCache' = [memCache EXCEPT !.present = FALSE, !.entries = 0]
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirA, journalDirB,
                   deliveredPos, deliveredIst, crossDirReadResult, eventLog>>

ExternalPrimaryAdvance ==
    /\ journalDirA.present
    /\ journalDirA.stamp = primaryStamp
    /\ primaryPos = "Closed"
    /\ primaryStamp < 2
    /\ primaryPos' = "Open"
    /\ primaryStamp' = primaryStamp + 1
    /\ eventLog' = AppendEvent("PersistPrimary")
    /\ UNCHANGED <<primaryIst, journalDirA, journalDirB, memCache,
                   deliveredPos, deliveredIst, crossDirReadResult>>

GuardDiscardStaleJournal ==
    /\ journalDirA.present
    /\ (~journalDirA.valid \/ journalDirA.stamp # primaryStamp)
    /\ journalDirA' = EmptyJournal
    /\ memCache' = IF memCache.present /\ memCache.stamp # primaryStamp
                   THEN [memCache EXCEPT !.present = FALSE, !.entries = 0]
                   ELSE memCache
    /\ eventLog' = AppendEvent("GuardRejectStaleJournal")
    /\ UNCHANGED <<primaryPos, primaryIst, primaryStamp, journalDirB,
                   deliveredPos, deliveredIst, crossDirReadResult>>

ResetEpoch ==
    /\ primaryPos = "Open"
    /\ primaryIst = "Open"
    /\ ~journalDirA.present
    /\ ~journalDirB.present
    /\ primaryPos' = "Closed"
    /\ primaryIst' = "Closed"
    /\ primaryStamp' = 0
    /\ memCache' = [present |-> FALSE, dir |-> "DirA", stamp |-> 0,
                    jStamp |-> 0, pos |-> "Closed", ist |-> "Closed", entries |-> 0]
    /\ deliveredPos' = 0
    /\ deliveredIst' = 0
    /\ crossDirReadResult' = [pos |-> "Closed", ist |-> "Closed"]
    /\ eventLog' = AppendEvent("ResetEpoch")
    /\ UNCHANGED <<journalDirA, journalDirB>>

Next ==
    \/ DeliverPosAndPersist
    \/ DeliverPosAndJournalFallback
    \/ DeliverIstAndPersist
    \/ FlushPendingToPrimary
    \/ CrossDirReadProbe
    \/ WorkerRestartAndReload
    \/ EvictMemorySimulateRestart
    \/ ExternalPrimaryAdvance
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
    (memCache.present /\ memCache.dir = "DirA" /\ ~journalDirB.present) =>
        (EffectivePosFor("DirB") = primaryPos /\ EffectiveIstFor("DirB") = primaryIst)

PrimaryNeverExceedsDelivered ==
    /\ (primaryPos = "Open" => deliveredPos = 1)
    /\ (primaryIst = "Open" => deliveredIst = 1)

EventuallyConverges ==
    (primaryPos = "Closed" /\ primaryIst = "Closed") ~>
        (primaryPos = "Open" /\ primaryIst = "Open")
=============================================================================
