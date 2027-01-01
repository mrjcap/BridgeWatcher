------------------------ MODULE BridgeStatusLifecycle ------------------------
(*
REFINEMENT MAPPING
  BridgeStatusLifecycle models scheduled closure detection, HTML status priority,
  OCR retry/permanent-failure hash tracking, DST/seconds time-bound evaluation,
  transient Unknown overwrite protection, stray-image gating, and consecutive
  open confirmation polls.

  Variables -> source state:
    bridgeStatus      -> GefyraStatus on snapshot record (BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1:L712-L760)
    imageHash         -> ImageHash on snapshot record (BridgeWatcher/Private/Invoke-BridgeClosedNotification.ps1:L205-L207)
    fallbackHash      -> FallbackNotifiedImageHash on snapshot record (BridgeWatcher/Private/Invoke-BridgeClosedNotification.ps1:L223)
    ocrOutcome        -> OCR outcome per poll ("None", "Valid", "TransientFailed", "PermFailed") (BridgeWatcher/Private/Invoke-BridgeOCRRequest.ps1:L122-L139)
    ocrCallsForHash   -> Cumulative Vision API invocations for unchanged schedule image hash
    scheduleBound     -> Resolved closure window state ("None", "Future", "Active", "InvalidDst", "Expired") (BridgeWatcher/Private/ConvertFrom-BridgeOCRResult.ps1:L94-L101, BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1:L502-L513)
    hasSecondsInTo    -> Whether persisted To bound carries :ss seconds (BridgeWatcher/Private/ConvertTo-BridgeTimeRange.ps1:L4, BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1:L484)
    minToGuard        -> Active MinimumTo lower-bound guard (BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1:L615-L617)
    openConfirmCount  -> Observation.ConsecutiveOpenCount (BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1:L647-L648)
    strayImage        -> HasScheduleImage flag on Open page (BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1:L111-L116)
    bothIconsPresent  -> Both always-close and schedule icons present in panel (BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1:L152-L163)
    faultBudget       -> Finite bound on transient faults to ensure termination/liveness exploration

  Atomic actions -> source ranges:
    DetectScheduledClosure      -> Invoke-BridgeStatusComparison.ps1:L350-L390, Get-BridgeStatusFromHtml.ps1:L152-L163
    DetectPermanentClosure      -> Get-BridgeStatusFromHtml.ps1:L152-L163
    DetectMaintenanceClosure    -> Invoke-BridgeStatusComparison.ps1:L712-L717
    DetectOcrFailure            -> Invoke-BridgeClosedNotification.ps1:L185-L239
    RetryOcrOnUnchangedHash     -> Invoke-BridgeStatusComparison.ps1:L368-L390, Invoke-BridgeClosedNotification.ps1:L185-L239
    RecoverOcrOnRetry           -> Invoke-BridgeClosedNotification.ps1:L193-L201
    ObserveTransientUnknown     -> Invoke-BridgeStatusComparison.ps1:L733-L741, Update-BridgeStatus.ps1:L1253-L1270
    AdvanceScheduleBound        -> Invoke-BridgeStatusComparison.ps1:L480-L514, L609-L618
    ObserveStrayScheduleImage   -> Invoke-BridgeStatusComparison.ps1:L748-L753
    ClearStrayScheduleImage     -> Invoke-BridgeStatusComparison.ps1:L405-L427
    GuardAbortUnexpiredOpenPoll -> Invoke-BridgeStatusComparison.ps1:L610-L618
    AccumulateOpenConfirmation  -> Invoke-BridgeStatusComparison.ps1:L644-L648
    ConfirmScheduledReopening   -> Invoke-BridgeStatusComparison.ps1:L636-L649
    ReopenFromUnguardedClosure  -> Invoke-BridgeStatusComparison.ps1:L747-L760
    ResetCycle                  -> Quiescent cycle reset (no deadlock masking)

  External boundary assumptions:
    - Real wall-clock progression and Europe/Athens DST transition rules are abstracted into AdvanceScheduleBound.
    - Verified empirically via live pwsh 7.7.1 probes in spec/verify.mjs --prove-claims.
*)
EXTENDS Integers

CONSTANTS
    MaxConfirmPolls,
    MaxFaults,
    GuardShiftInvalidDst,
    GuardRejectUnknownOverwrite,
    GuardStopPermanentOcrLoop,
    GuardPermanentlyClosedPriority,
    GuardParseSecondsInTo

VARIABLES
    bridgeStatus,
    imageHash,
    fallbackHash,
    ocrOutcome,
    ocrCallsForHash,
    scheduleBound,
    hasSecondsInTo,
    minToGuard,
    openConfirmCount,
    strayImage,
    bothIconsPresent,
    faultBudget

vars == <<bridgeStatus, imageHash, fallbackHash, ocrOutcome, ocrCallsForHash,
          scheduleBound, hasSecondsInTo, minToGuard, openConfirmCount,
          strayImage, bothIconsPresent, faultBudget>>

Statuses == {"Open", "ClosedSchedule", "ClosedMaint", "ClosedPerm", "Unknown"}
Hashes == {"None", "H1", "H2"}
OcrOutcomes == {"None", "Valid", "TransientFailed", "PermFailed"}
Bounds == {"None", "Future", "Active", "InvalidDst", "Expired"}

TypeOK ==
    /\ bridgeStatus \in Statuses
    /\ imageHash \in Hashes
    /\ fallbackHash \in Hashes
    /\ ocrOutcome \in OcrOutcomes
    /\ ocrCallsForHash \in 0..2
    /\ scheduleBound \in Bounds
    /\ hasSecondsInTo \in BOOLEAN
    /\ minToGuard \in BOOLEAN
    /\ openConfirmCount \in 0..MaxConfirmPolls
    /\ strayImage \in BOOLEAN
    /\ bothIconsPresent \in BOOLEAN
    /\ faultBudget \in 0..MaxFaults

Init ==
    /\ bridgeStatus = "Open"
    /\ imageHash = "None"
    /\ fallbackHash = "None"
    /\ ocrOutcome = "None"
    /\ ocrCallsForHash = 0
    /\ scheduleBound = "None"
    /\ hasSecondsInTo = FALSE
    /\ minToGuard = FALSE
    /\ openConfirmCount = 0
    /\ strayImage = FALSE
    /\ bothIconsPresent = FALSE
    /\ faultBudget = MaxFaults

DetectScheduledClosure(h, b, withSec) ==
    /\ bridgeStatus = "Open"
    /\ h \in {"H1", "H2"}
    /\ b \in {"Future", "Active", "InvalidDst"}
    /\ withSec \in BOOLEAN
    /\ bridgeStatus' = "ClosedSchedule"
    /\ imageHash' = h
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "Valid"
    /\ ocrCallsForHash' = 1
    /\ scheduleBound' = b
    /\ hasSecondsInTo' = withSec
    /\ minToGuard' = TRUE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ bothIconsPresent' = FALSE
    /\ UNCHANGED <<faultBudget>>

DetectPermanentClosure(both) ==
    /\ bridgeStatus = "Open"
    /\ both \in BOOLEAN
    /\ bridgeStatus' = IF both /\ ~GuardPermanentlyClosedPriority
                       THEN "ClosedSchedule"
                       ELSE "ClosedPerm"
    /\ bothIconsPresent' = both
    /\ imageHash' = IF both /\ ~GuardPermanentlyClosedPriority THEN "H1" ELSE "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = IF both /\ ~GuardPermanentlyClosedPriority THEN "Valid" ELSE "None"
    /\ ocrCallsForHash' = IF both /\ ~GuardPermanentlyClosedPriority THEN 1 ELSE 0
    /\ scheduleBound' = IF both /\ ~GuardPermanentlyClosedPriority THEN "Active" ELSE "None"
    /\ hasSecondsInTo' = FALSE
    /\ minToGuard' = IF both /\ ~GuardPermanentlyClosedPriority THEN TRUE ELSE FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ UNCHANGED <<faultBudget>>

DetectMaintenanceClosure ==
    /\ bridgeStatus = "Open"
    /\ bridgeStatus' = "ClosedMaint"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ ocrCallsForHash' = 0
    /\ scheduleBound' = "None"
    /\ hasSecondsInTo' = FALSE
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ bothIconsPresent' = FALSE
    /\ UNCHANGED <<faultBudget>>

DetectOcrFailure(h, kind) ==
    /\ bridgeStatus \in {"Open", "ClosedSchedule"}
    /\ faultBudget > 0
    /\ h \in {"H1", "H2"}
    /\ kind \in {"TransientFailed", "PermFailed"}
    /\ fallbackHash # h
    /\ bridgeStatus' = "ClosedSchedule"
    /\ imageHash' = IF kind = "PermFailed" /\ GuardStopPermanentOcrLoop THEN h ELSE "None"
    /\ fallbackHash' = h
    /\ ocrOutcome' = kind
    /\ ocrCallsForHash' = 1
    /\ scheduleBound' = scheduleBound
    /\ hasSecondsInTo' = hasSecondsInTo
    /\ minToGuard' = IF bridgeStatus = "ClosedSchedule" THEN minToGuard ELSE FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ bothIconsPresent' = FALSE
    /\ faultBudget' = faultBudget - 1

RetryOcrOnUnchangedHash ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "PermFailed"
    /\ fallbackHash # "None"
    /\ ocrCallsForHash < 2
    /\ faultBudget > 0
    /\ ocrCallsForHash' = IF imageHash = "None" \/ ~GuardStopPermanentOcrLoop
                          THEN ocrCallsForHash + 1
                          ELSE ocrCallsForHash
    /\ faultBudget' = faultBudget - 1
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   scheduleBound, hasSecondsInTo, minToGuard,
                   openConfirmCount, strayImage, bothIconsPresent>>

RecoverOcrOnRetry(h, b) ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome = "TransientFailed"
    /\ h \in {"H1", "H2"}
    /\ b \in {"Future", "Active"}
    /\ imageHash' = h
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "Valid"
    /\ ocrCallsForHash' = 1
    /\ scheduleBound' = b
    /\ hasSecondsInTo' = FALSE
    /\ minToGuard' = TRUE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ UNCHANGED <<bridgeStatus, bothIconsPresent, faultBudget>>

ObserveTransientUnknown ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ faultBudget > 0
    /\ IF GuardRejectUnknownOverwrite
       THEN /\ bridgeStatus' = bridgeStatus
            /\ scheduleBound' = scheduleBound
            /\ hasSecondsInTo' = hasSecondsInTo
            /\ minToGuard' = minToGuard
            /\ openConfirmCount' = openConfirmCount
       ELSE /\ bridgeStatus' = "Unknown"
            /\ scheduleBound' = "None"
            /\ hasSecondsInTo' = FALSE
            /\ minToGuard' = FALSE
            /\ openConfirmCount' = 0
    /\ faultBudget' = faultBudget - 1
    /\ UNCHANGED <<imageHash, fallbackHash, ocrOutcome, ocrCallsForHash,
                   strayImage, bothIconsPresent>>

AdvanceScheduleBound ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ (ocrOutcome = "Valid" \/ ocrOutcome = "PermFailed")
    /\ scheduleBound \in {"Future", "Active", "InvalidDst"}
    /\ (scheduleBound # "InvalidDst" \/ GuardShiftInvalidDst)
    /\ scheduleBound' = IF scheduleBound = "Future"
                        THEN "Active"
                        ELSE "Expired"
    /\ minToGuard' = IF scheduleBound = "Future" THEN minToGuard ELSE FALSE
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, hasSecondsInTo, openConfirmCount,
                   strayImage, bothIconsPresent, faultBudget>>

ObserveStrayScheduleImage ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ scheduleBound = "Expired"
    /\ minToGuard = FALSE
    /\ strayImage = FALSE
    /\ faultBudget > 0
    /\ strayImage' = TRUE
    /\ openConfirmCount' = 0
    /\ faultBudget' = faultBudget - 1
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, scheduleBound, hasSecondsInTo,
                   minToGuard, bothIconsPresent>>

ClearStrayScheduleImage ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ strayImage = TRUE
    /\ strayImage' = FALSE
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, scheduleBound, hasSecondsInTo,
                   minToGuard, openConfirmCount, bothIconsPresent, faultBudget>>

GuardAbortUnexpiredOpenPoll ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ (scheduleBound \in {"Future", "Active", "InvalidDst"} \/ minToGuard = TRUE)
    /\ (faultBudget > 0 \/ (scheduleBound = "InvalidDst" /\ ~GuardShiftInvalidDst))
    /\ openConfirmCount' = 0
    /\ faultBudget' = IF faultBudget > 0 THEN faultBudget - 1 ELSE 0
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, scheduleBound, hasSecondsInTo,
                   minToGuard, strayImage, bothIconsPresent>>

BoundSatisfied ==
    \/ scheduleBound = "Expired"
    \/ (scheduleBound = "None" /\ ocrOutcome = "PermFailed")
    \/ (scheduleBound \in {"Future", "Active"} /\ hasSecondsInTo /\ ~GuardParseSecondsInTo)

AccumulateOpenConfirmation ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome \in {"Valid", "PermFailed"}
    /\ BoundSatisfied
    /\ (minToGuard = FALSE \/ (hasSecondsInTo /\ ~GuardParseSecondsInTo))
    /\ strayImage = FALSE
    /\ openConfirmCount + 1 < MaxConfirmPolls
    /\ openConfirmCount' = openConfirmCount + 1
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, scheduleBound, hasSecondsInTo,
                   minToGuard, strayImage, bothIconsPresent, faultBudget>>

ConfirmScheduledReopening ==
    /\ bridgeStatus = "ClosedSchedule"
    /\ ocrOutcome \in {"Valid", "PermFailed"}
    /\ BoundSatisfied
    /\ (minToGuard = FALSE \/ (hasSecondsInTo /\ ~GuardParseSecondsInTo))
    /\ strayImage = FALSE
    /\ openConfirmCount + 1 = MaxConfirmPolls
    /\ bridgeStatus' = "Open"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ ocrCallsForHash' = 0
    /\ scheduleBound' = "None"
    /\ hasSecondsInTo' = FALSE
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ bothIconsPresent' = FALSE
    /\ UNCHANGED <<faultBudget>>

ReopenFromUnguardedClosure ==
    /\ bridgeStatus \in {"ClosedMaint", "ClosedPerm", "Unknown"}
    /\ bridgeStatus' = "Open"
    /\ imageHash' = "None"
    /\ fallbackHash' = "None"
    /\ ocrOutcome' = "None"
    /\ ocrCallsForHash' = 0
    /\ scheduleBound' = "None"
    /\ hasSecondsInTo' = FALSE
    /\ minToGuard' = FALSE
    /\ openConfirmCount' = 0
    /\ strayImage' = FALSE
    /\ bothIconsPresent' = FALSE
    /\ UNCHANGED <<faultBudget>>

ResetCycle ==
    /\ bridgeStatus = "Open"
    /\ faultBudget < MaxFaults
    /\ faultBudget' = MaxFaults
    /\ UNCHANGED <<bridgeStatus, imageHash, fallbackHash, ocrOutcome,
                   ocrCallsForHash, scheduleBound, hasSecondsInTo,
                   minToGuard, openConfirmCount, strayImage, bothIconsPresent>>

Next ==
    \/ \E h \in {"H1", "H2"}, b \in {"Future", "Active", "InvalidDst"}, s \in BOOLEAN :
          DetectScheduledClosure(h, b, s)
    \/ \E both \in BOOLEAN : DetectPermanentClosure(both)
    \/ DetectMaintenanceClosure
    \/ \E h \in {"H1", "H2"}, k \in {"TransientFailed", "PermFailed"} :
          DetectOcrFailure(h, k)
    \/ RetryOcrOnUnchangedHash
    \/ \E h \in {"H1", "H2"}, b \in {"Future", "Active"} : RecoverOcrOnRetry(h, b)
    \/ ObserveTransientUnknown
    \/ AdvanceScheduleBound
    \/ ObserveStrayScheduleImage
    \/ ClearStrayScheduleImage
    \/ GuardAbortUnexpiredOpenPoll
    \/ AccumulateOpenConfirmation
    \/ ConfirmScheduledReopening
    \/ ReopenFromUnguardedClosure
    \/ ResetCycle

Fairness ==
    /\ WF_vars(AdvanceScheduleBound)
    /\ WF_vars(ClearStrayScheduleImage)
    /\ WF_vars(AccumulateOpenConfirmation)
    /\ WF_vars(ConfirmScheduledReopening)
    /\ WF_vars(ReopenFromUnguardedClosure)
    /\ WF_vars(RecoverOcrOnRetry("H1", "Active"))

Spec == Init /\ [][Next]_vars /\ Fairness

OpenStateIsClean ==
    bridgeStatus = "Open" =>
        (imageHash = "None" /\ fallbackHash = "None" /\ minToGuard = FALSE /\
         openConfirmCount = 0 /\ ocrCallsForHash = 0 /\ bothIconsPresent = FALSE)

NoPrematureOpen ==
    [][(bridgeStatus = "ClosedSchedule" /\ bridgeStatus' = "Open") =>
        ((scheduleBound = "Expired" \/ (scheduleBound = "None" /\ ocrOutcome = "PermFailed")) /\
         minToGuard = FALSE /\ strayImage = FALSE /\ openConfirmCount + 1 = MaxConfirmPolls)]_vars

NoUnknownStateOverwrite ==
    bridgeStatus # "Unknown"

PermanentClosureNeverDowngraded ==
    bothIconsPresent => bridgeStatus = "ClosedPerm"

NoUnboundedPermanentOcrRetry ==
    ocrOutcome = "PermFailed" => ocrCallsForHash <= 1

NoStuckClosed ==
    (bridgeStatus \in {"ClosedSchedule", "ClosedMaint", "ClosedPerm"}) ~> (bridgeStatus = "Open")

NotScheduledExpiredReachedWitness ==
    ~(bridgeStatus = "ClosedSchedule" /\ scheduleBound = "Expired")

NotPermanentOcrStoppedWitness ==
    ~(ocrOutcome = "PermFailed" /\ ocrCallsForHash = 1)
=============================================================================
