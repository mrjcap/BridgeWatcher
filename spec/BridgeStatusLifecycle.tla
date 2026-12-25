------------------------ MODULE BridgeStatusLifecycle ------------------------
EXTENDS Integers, Sequences

CONSTANTS MaxConfirmPolls, MaxFaults, MaxLogLen

VARIABLES
    bridgeStatus,
    imageHash,
    fallbackHash,
    ocrOutcome,
    scheduleBound,
    minToGuard,
    openConfirmCount,
    strayImage,
    faultBudget,
    eventLog

vars == <<bridgeStatus, imageHash, fallbackHash, ocrOutcome, scheduleBound,
          minToGuard, openConfirmCount, strayImage, faultBudget, eventLog>>

Statuses == {"Open", "ClosedSchedule", "ClosedMaint"}
Hashes == {"None", "H1", "H2"}
OcrOutcomes == {"None", "Valid", "Failed"}
Bounds == {"None", "Future", "Active", "Expired"}
Events == {
    "ClosedAlert", "FallbackSent", "OpenedAlert",
    "GuardAbortStray", "GuardAbortUnexpired", "GuardAbortUnconfirmed",
    "GuardAbortDuplicateFallback", "CycleReset"
}

AppendEvent(e) ==
    IF Len(eventLog) < MaxLogLen
    THEN Append(eventLog, e)
    ELSE Append(Tail(eventLog), e)

TypeOK ==
    /\ bridgeStatus \in Statuses
    /\ imageHash \in Hashes
    /\ fallbackHash \in Hashes
    /\ ocrOutcome \in OcrOutcomes
    /\ scheduleBound \in Bounds
    /\ minToGuard \in BOOLEAN
    /\ openConfirmCount \in 0..MaxConfirmPolls
    /\ strayImage \in BOOLEAN
    /\ faultBudget \in 0..MaxFaults
    /\ eventLog \in Seq(Events)
    /\ Len(eventLog) <= MaxLogLen

Init ==
    /\ bridgeStatus = "Open"
    /\ imageHash = "None"
    /\ fallbackHash = "None"
    /\ ocrOutcome = "None"
    /\ scheduleBound = "None"
    /\ minToGuard = FALSE
    /\ openConfirmCount = 0
    /\ strayImage = FALSE
    /\ faultBudget = MaxFaults
    /\ eventLog = << >>

DetectScheduledClosure(h, b) ==
    /\ bridgeStatus = "Open"
    /\ h \in {"H1", "H2"}
    /\ b \in {"Future", "Active"}
    /\ bridgeStatus' = "ClosedSchedule"
    /\ imageHash' = h
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "Valid"
    /\ scheduleBound' = b
    /\ minToGuard' = TRUE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ eventLog' = AppendEvent("ClosedAlert")
    /\ UNCHANGED <<faultBudget>>

DetectMaintenanceClosure ==
    /\ bridgeStatus = "Open"
    /\ bridgeStatus' = "ClosedMaint"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ scheduleBound' = "None"
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ eventLog' = AppendEvent("ClosedAlert")
    /\ UNCHANGED <<faultBudget>>

DetectOcrFailureFirstFallback(h) ==
    /\ bridgeStatus \in {"Open", "ClosedSchedule"}
    /\ faultBudget > 0
    /\ h \in {"H1", "H2"}
    /\ fallbackHash # h
    /\ bridgeStatus' = "ClosedSchedule"
    /\ imageHash' = "None"
    /\ fallbackHash' = h
    /\ ocrOutcome' = "Failed"
    /\ scheduleBound' = scheduleBound
    /\ minToGuard' = IF bridgeStatus = "ClosedSchedule" THEN minToGuard ELSE FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ faultBudget' = faultBudget - 1
    /\ eventLog' = AppendEvent("FallbackSent")

GuardAbortDuplicateFallback(h) ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "Failed"
    /\ faultBudget > 0
    /\ h \in {"H1", "H2"}
    /\ fallbackHash = h
    /\ imageHash' = "None"
    /\ faultBudget' = faultBudget - 1
    /\ eventLog' = AppendEvent("GuardAbortDuplicateFallback")
    /\ UNCHANGED <<bridgeStatus, fallbackHash, ocrOutcome, scheduleBound,
                   minToGuard, openConfirmCount, strayImage>>

RecoverOcrOnRetry(h, b) ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "Failed"
    /\ h \in {"H1", "H2"}
    /\ b \in {"Future", "Active"}
    /\ (scheduleBound = "None" \/ scheduleBound = "Future" \/ b = "Active")
    /\ imageHash' = h
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "Valid"
    /\ scheduleBound' = b
    /\ minToGuard' = TRUE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ eventLog' = AppendEvent("ClosedAlert")
    /\ UNCHANGED <<bridgeStatus, faultBudget>>

AdvanceScheduleBound ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "Valid"
    /\ scheduleBound \in {"Future", "Active"}
    /\ scheduleBound' = IF scheduleBound = "Future" THEN "Active" ELSE "Expired"
    /\ minToGuard' = IF scheduleBound = "Active" THEN FALSE ELSE minToGuard
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   openConfirmCount, strayImage, faultBudget, eventLog>>

ObserveStrayScheduleImage ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ scheduleBound = "Expired"
    /\ minToGuard = FALSE
    /\ strayImage = FALSE
    /\ faultBudget > 0
    /\ strayImage' = TRUE
    /\ openConfirmCount' = 0
    /\ faultBudget' = faultBudget - 1
    /\ eventLog' = AppendEvent("GuardAbortStray")
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, minToGuard>>

ClearStrayScheduleImage ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ strayImage = TRUE
    /\ strayImage' = FALSE
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, minToGuard, openConfirmCount, faultBudget, eventLog>>

GuardAbortUnexpiredOpenPoll ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ (scheduleBound \in {"Future", "Active"} \/ minToGuard = TRUE)
    /\ faultBudget > 0
    /\ openConfirmCount' = 0
    /\ faultBudget' = faultBudget - 1
    /\ eventLog' = AppendEvent("GuardAbortUnexpired")
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, minToGuard, strayImage>>

AccumulateOpenConfirmation ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "Valid"
    /\ scheduleBound = "Expired"
    /\ minToGuard = FALSE
    /\ strayImage = FALSE
    /\ openConfirmCount < MaxConfirmPolls
    /\ openConfirmCount' = openConfirmCount + 1
    /\ eventLog' = AppendEvent("GuardAbortUnconfirmed")
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, minToGuard, strayImage, faultBudget>>

ConfirmScheduledReopening ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "Valid"
    /\ scheduleBound = "Expired"
    /\ minToGuard = FALSE
    /\ strayImage = FALSE
    /\ openConfirmCount = MaxConfirmPolls
    /\ bridgeStatus' = "Open"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ scheduleBound' = "None"
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ eventLog' = AppendEvent("OpenedAlert")
    /\ UNCHANGED <<faultBudget>>

ReopenFromMaintenance ==
    /\ bridgeStatus = "ClosedMaint"
    /\ bridgeStatus' = "Open"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ scheduleBound' = "None"
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ eventLog' = AppendEvent("OpenedAlert")
    /\ UNCHANGED <<faultBudget>>

ResetCycle ==
    /\ bridgeStatus = "Open"
    /\ (Len(eventLog) > 0 \/ faultBudget < MaxFaults)
    /\ imageHash = "None"
    /\ fallbackHash = "None"
    /\ faultBudget' = MaxFaults
    /\ eventLog' = << >>
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, minToGuard, openConfirmCount, strayImage>>

Next ==
    \/ \E h \in {"H1", "H2"}, b \in {"Future", "Active"} : DetectScheduledClosure(h, b)
    \/ DetectMaintenanceClosure
    \/ \E h \in {"H1", "H2"} : DetectOcrFailureFirstFallback(h)
    \/ \E h \in {"H1", "H2"} : GuardAbortDuplicateFallback(h)
    \/ \E h \in {"H1", "H2"}, b \in {"Future", "Active"} : RecoverOcrOnRetry(h, b)
    \/ AdvanceScheduleBound
    \/ ObserveStrayScheduleImage
    \/ ClearStrayScheduleImage
    \/ GuardAbortUnexpiredOpenPoll
    \/ AccumulateOpenConfirmation
    \/ ConfirmScheduledReopening
    \/ ReopenFromMaintenance
    \/ ResetCycle

Fairness ==
    /\ WF_vars(AdvanceScheduleBound)
    /\ WF_vars(ClearStrayScheduleImage)
    /\ WF_vars(AccumulateOpenConfirmation)
    /\ WF_vars(ConfirmScheduledReopening)
    /\ WF_vars(ReopenFromMaintenance)
    /\ WF_vars(\E h \in {"H1", "H2"}, b \in {"Future", "Active"} : RecoverOcrOnRetry(h, b))

Spec == Init /\ [][Next]_vars /\ Fairness

NoPrematureOpen ==
    (Len(eventLog) > 0 /\ eventLog[Len(eventLog)] = "OpenedAlert") =>
        (bridgeStatus = "Open" /\ minToGuard = FALSE /\ strayImage = FALSE)

FailedOcrLeavesHashRetryable ==
    (bridgeStatus = "ClosedSchedule" /\ ocrOutcome = "Failed") =>
        (imageHash = "None" /\ fallbackHash # "None")

OpenStateIsClean ==
    bridgeStatus = "Open" =>
        (imageHash = "None" /\ fallbackHash = "None" /\ minToGuard = FALSE /\ openConfirmCount = 0)

NoStuckClosed ==
    (bridgeStatus \in {"ClosedSchedule", "ClosedMaint"}) ~> (bridgeStatus = "Open")
=============================================================================
