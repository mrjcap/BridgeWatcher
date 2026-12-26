-------------------- MODULE CrossProcessLockingAndLogs --------------------
EXTENDS Integers, Sequences

CONSTANTS MaxLogLen

VARIABLES
    pc,
    lockHolder,
    lockDomain,
    parentDirState,
    snapPresent,
    tmpPresent,
    bakPresent,
    snapVersion,
    logBomCount,
    activeLockPresent,
    eventLog

vars == <<pc, lockHolder, lockDomain, parentDirState, snapPresent, tmpPresent,
          bakPresent, snapVersion, logBomCount, activeLockPresent, eventLog>>

Workers == {"w1", "w2"}
PCs == {"Idle", "Acquiring", "CS", "WritingTmp", "Restoring", "Done"}
Domains == {"None", "ParentDir", "TempDir"}
ParentStates == {"Exists", "Missing", "Blocked"}
Events == {
    "AcquireParent", "AcquireTemp", "CreateParent",
    "StageTmp", "AtomicReplace", "ReplaceFail", "RestoreBak",
    "PruneExpired", "Release", "ResetCycle"
}

AppendEvent(e) ==
    IF Len(eventLog) < MaxLogLen
    THEN Append(eventLog, e)
    ELSE Append(Tail(eventLog), e)

TypeOK ==
    /\ pc \in [Workers -> PCs]
    /\ lockHolder \in (Workers \cup {"None"})
    /\ lockDomain \in [Workers -> Domains]
    /\ parentDirState \in ParentStates
    /\ snapPresent \in BOOLEAN
    /\ tmpPresent \in BOOLEAN
    /\ bakPresent \in BOOLEAN
    /\ snapVersion \in 0..2
    /\ logBomCount \in 0..1
    /\ activeLockPresent \in BOOLEAN
    /\ eventLog \in Seq(Events)

Init ==
    /\ pc = [w \in Workers |-> "Idle"]
    /\ lockHolder = "None"
    /\ lockDomain = [w \in Workers |-> "None"]
    /\ parentDirState = "Missing"
    /\ snapPresent = TRUE
    /\ tmpPresent = FALSE
    /\ bakPresent = FALSE
    /\ snapVersion = 0
    /\ logBomCount = 0
    /\ activeLockPresent = TRUE
    /\ eventLog = << >>

RequestLock(w) ==
    /\ pc[w] = "Idle"
    /\ pc' = [pc EXCEPT ![w] = "Acquiring"]
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, snapPresent,
                   tmpPresent, bakPresent, snapVersion, logBomCount,
                   activeLockPresent, eventLog>>

CreateMissingParentAndAcquire(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Missing"
    /\ lockHolder = "None"
    /\ parentDirState' = "Exists"
    /\ lockHolder' = w
    /\ lockDomain' = [lockDomain EXCEPT ![w] = "ParentDir"]
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ eventLog' = AppendEvent("CreateParent")
    /\ UNCHANGED <<snapPresent, tmpPresent, bakPresent, snapVersion,
                   logBomCount, activeLockPresent>>

AcquireParentLock(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Exists"
    /\ lockHolder = "None"
    /\ lockHolder' = w
    /\ lockDomain' = [lockDomain EXCEPT ![w] = "ParentDir"]
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ eventLog' = AppendEvent("AcquireParent")
    /\ UNCHANGED <<parentDirState, snapPresent, tmpPresent, bakPresent,
                   snapVersion, logBomCount, activeLockPresent>>

FallbackTempLockWhenBlocked(w) ==
    /\ pc[w] = "Acquiring"
    /\ parentDirState = "Blocked"
    /\ lockHolder = "None"
    /\ lockHolder' = w
    /\ lockDomain' = [lockDomain EXCEPT ![w] = "TempDir"]
    /\ pc' = [pc EXCEPT ![w] = "CS"]
    /\ eventLog' = AppendEvent("AcquireTemp")
    /\ UNCHANGED <<parentDirState, snapPresent, tmpPresent, bakPresent,
                   snapVersion, logBomCount, activeLockPresent>>

StageTempSnapshot(w) ==
    /\ pc[w] = "CS"
    /\ lockHolder = w
    /\ ~tmpPresent
    /\ ~bakPresent
    /\ tmpPresent' = TRUE
    /\ pc' = [pc EXCEPT ![w] = "WritingTmp"]
    /\ eventLog' = AppendEvent("StageTmp")
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, snapPresent,
                   bakPresent, snapVersion, logBomCount, activeLockPresent>>

AtomicReplaceSuccess(w) ==
    /\ pc[w] = "WritingTmp"
    /\ lockHolder = w
    /\ tmpPresent
    /\ tmpPresent' = FALSE
    /\ snapPresent' = TRUE
    /\ bakPresent' = FALSE
    /\ snapVersion' = IF snapVersion < 2 THEN snapVersion + 1 ELSE 2
    /\ logBomCount' = 1
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ eventLog' = AppendEvent("AtomicReplace")
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, activeLockPresent>>

AtomicReplaceFailLeavingBackup(w) ==
    /\ pc[w] = "WritingTmp"
    /\ lockHolder = w
    /\ tmpPresent
    /\ snapPresent
    /\ tmpPresent' = FALSE
    /\ snapPresent' = FALSE
    /\ bakPresent' = TRUE
    /\ pc' = [pc EXCEPT ![w] = "Restoring"]
    /\ eventLog' = AppendEvent("ReplaceFail")
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, snapVersion,
                   logBomCount, activeLockPresent>>

RestoreBackupSnapshot(w) ==
    /\ pc[w] = "Restoring"
    /\ lockHolder = w
    /\ bakPresent
    /\ ~snapPresent
    /\ snapPresent' = TRUE
    /\ bakPresent' = FALSE
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ eventLog' = AppendEvent("RestoreBak")
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, tmpPresent,
                   snapVersion, logBomCount, activeLockPresent>>

PruneExpiredLogsSafe(w) ==
    /\ pc[w] = "CS"
    /\ lockHolder = w
    /\ activeLockPresent' = TRUE
    /\ logBomCount' = 1
    /\ pc' = [pc EXCEPT ![w] = "Done"]
    /\ eventLog' = AppendEvent("PruneExpired")
    /\ UNCHANGED <<lockHolder, lockDomain, parentDirState, snapPresent,
                   tmpPresent, bakPresent, snapVersion>>

ReleaseLock(w) ==
    /\ pc[w] = "Done"
    /\ lockHolder = w
    /\ lockHolder' = "None"
    /\ lockDomain' = [lockDomain EXCEPT ![w] = "None"]
    /\ pc' = [pc EXCEPT ![w] = "Idle"]
    /\ eventLog' = AppendEvent("Release")
    /\ UNCHANGED <<parentDirState, snapPresent, tmpPresent, bakPresent,
                   snapVersion, logBomCount, activeLockPresent>>

ParentDirRemovedBetweenRuns ==
    /\ lockHolder = "None"
    /\ \A w \in Workers : pc[w] = "Idle"
    /\ parentDirState \in {"Exists", "Blocked"}
    /\ parentDirState' = "Missing"
    /\ eventLog' = AppendEvent("ResetCycle")
    /\ UNCHANGED <<pc, lockHolder, lockDomain, snapPresent, tmpPresent,
                   bakPresent, snapVersion, logBomCount, activeLockPresent>>

ParentDirBlockedBetweenRuns ==
    /\ lockHolder = "None"
    /\ \A w \in Workers : pc[w] = "Idle"
    /\ parentDirState \in {"Missing", "Exists"}
    /\ parentDirState' = "Blocked"
    /\ eventLog' = AppendEvent("ResetCycle")
    /\ UNCHANGED <<pc, lockHolder, lockDomain, snapPresent, tmpPresent,
                   bakPresent, snapVersion, logBomCount, activeLockPresent>>

Next ==
    \/ \E w \in Workers :
        \/ RequestLock(w)
        \/ CreateMissingParentAndAcquire(w)
        \/ AcquireParentLock(w)
        \/ FallbackTempLockWhenBlocked(w)
        \/ StageTempSnapshot(w)
        \/ AtomicReplaceSuccess(w)
        \/ AtomicReplaceFailLeavingBackup(w)
        \/ RestoreBackupSnapshot(w)
        \/ PruneExpiredLogsSafe(w)
        \/ ReleaseLock(w)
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
    ~(lockDomain["w1"] = "ParentDir" /\ lockDomain["w2"] = "TempDir") /\
    ~(lockDomain["w2"] = "ParentDir" /\ lockDomain["w1"] = "TempDir")

SnapshotNeverLost ==
    snapPresent \/ bakPresent

SingleBomOnDailyLog ==
    logBomCount <= 1

ActiveLockNeverPruned ==
    activeLockPresent = TRUE

SystemLockProgress ==
    (\E w \in Workers : pc[w] = "Acquiring") ~> (\E w \in Workers : pc[w] = "Done")

HolderAlwaysReleases ==
    \A w \in Workers : (pc[w] = "CS") ~> (pc[w] = "Idle")

NoWorkerStarvation ==
    \A w \in Workers : (pc[w] = "Acquiring") ~> (pc[w] = "CS")
=============================================================================
