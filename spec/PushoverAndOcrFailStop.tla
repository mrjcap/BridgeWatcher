---------------------- MODULE PushoverAndOcrFailStop ----------------------
EXTENDS Integers, Sequences

CONSTANTS MaxRetries, MaxLogLen

VARIABLES
    channel,
    urlScheme,
    urlHasCreds,
    originMatch,
    httpStatus,
    pushoverBody,
    imageBody,
    visionBody,
    attempt,
    credentialsSent,
    outcome,
    cachedHash,
    checkpointCommitted,
    eventLog

vars == <<channel, urlScheme, urlHasCreds, originMatch, httpStatus,
          pushoverBody, imageBody, visionBody, attempt, credentialsSent,
          outcome, cachedHash, checkpointCommitted, eventLog>>

Channels == {"Idle", "Pushover", "Image", "Vision"}
Schemes == {"https", "http"}
HttpStatuses == {"None", "200", "302", "400", "500"}
PushoverBodies == {"None", "Status1", "Status0", "Malformed"}
ImageBodies == {"None", "NonEmpty", "Empty0Bytes"}
VisionBodies == {"None", "Schedule", "TopLevelError", "ImageError", "Unreadable"}
Outcomes == {"Idle", "Pending", "Delivered", "Hashed", "Parsed", "EmptyFallback", "FailStop"}
Hashes == {"None", "ValidHash", "EmptyMd5"}
Events == {
    "GuardAbortUrl", "GuardAbortOrigin", "GuardAbortRedirect",
    "GuardAbortPushoverReject", "GuardAbortEmptyImage", "GuardAbortVisionError",
    "RetryTransient", "CommitSuccess", "ResetRequest"
}

AppendEvent(e) ==
    IF Len(eventLog) < MaxLogLen
    THEN Append(eventLog, e)
    ELSE Append(Tail(eventLog), e)

TypeOK ==
    /\ channel \in Channels
    /\ urlScheme \in Schemes
    /\ urlHasCreds \in BOOLEAN
    /\ originMatch \in BOOLEAN
    /\ httpStatus \in HttpStatuses
    /\ pushoverBody \in PushoverBodies
    /\ imageBody \in ImageBodies
    /\ visionBody \in VisionBodies
    /\ attempt \in 0..MaxRetries
    /\ credentialsSent \in BOOLEAN
    /\ outcome \in Outcomes
    /\ cachedHash \in Hashes
    /\ checkpointCommitted \in BOOLEAN
    /\ eventLog \in Seq(Events)

Init ==
    /\ channel = "Idle"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = TRUE
    /\ httpStatus = "None"
    /\ pushoverBody = "None"
    /\ imageBody = "None"
    /\ visionBody = "None"
    /\ attempt = 0
    /\ credentialsSent = FALSE
    /\ outcome = "Idle"
    /\ cachedHash = "None"
    /\ checkpointCommitted = FALSE
    /\ eventLog = << >>

StartRequest(ch, sch, creds, orig) ==
    /\ channel = "Idle"
    /\ ch \in {"Pushover", "Image", "Vision"}
    /\ sch \in Schemes
    /\ creds \in BOOLEAN
    /\ orig \in BOOLEAN
    /\ channel' = ch
    /\ urlScheme' = sch
    /\ urlHasCreds' = creds
    /\ originMatch' = orig
    /\ httpStatus' = "None"
    /\ pushoverBody' = "None"
    /\ imageBody' = "None"
    /\ visionBody' = "None"
    /\ attempt' = 0
    /\ credentialsSent' = FALSE
    /\ outcome' = "Pending"
    /\ cachedHash' = "None"
    /\ checkpointCommitted' = FALSE
    /\ UNCHANGED <<eventLog>>

GuardRejectUrl ==
    /\ outcome = "Pending"
    /\ attempt = 0
    /\ (urlScheme # "https" \/ urlHasCreds = TRUE)
    /\ outcome' = "FailStop"
    /\ credentialsSent' = FALSE
    /\ eventLog' = AppendEvent("GuardAbortUrl")
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, httpStatus,
                   pushoverBody, imageBody, visionBody, attempt, cachedHash,
                   checkpointCommitted>>

GuardRejectUntrustedImageOrigin ==
    /\ channel = "Image"
    /\ outcome = "Pending"
    /\ attempt = 0
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = FALSE
    /\ outcome' = "FailStop"
    /\ credentialsSent' = FALSE
    /\ eventLog' = AppendEvent("GuardAbortOrigin")
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, httpStatus,
                   pushoverBody, imageBody, visionBody, attempt, cachedHash,
                   checkpointCommitted>>

DispatchPushover(st, body) ==
    /\ channel = "Pushover"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ attempt < MaxRetries
    /\ st \in {"200", "302", "400", "500"}
    /\ body \in (IF st = "200" THEN {"Status1", "Status0", "Malformed"} ELSE {"None"})
    /\ attempt' = attempt + 1
    /\ credentialsSent' = TRUE
    /\ httpStatus' = st
    /\ pushoverBody' = body
    /\ IF st = "200" /\ body = "Status1" THEN
           /\ outcome' = "Delivered"
           /\ checkpointCommitted' = TRUE
           /\ eventLog' = AppendEvent("CommitSuccess")
       ELSE IF st \in {"302", "400"} \/ (st = "200" /\ body = "Status0") THEN
           /\ outcome' = "FailStop"
           /\ checkpointCommitted' = FALSE
           /\ eventLog' = AppendEvent(IF st = "302" THEN "GuardAbortRedirect" ELSE "GuardAbortPushoverReject")
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ checkpointCommitted' = FALSE
           /\ eventLog' = AppendEvent("GuardAbortPushoverReject")
       ELSE
           /\ outcome' = "Pending"
           /\ checkpointCommitted' = FALSE
           /\ eventLog' = AppendEvent("RetryTransient")
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, imageBody,
                   visionBody, cachedHash>>

DispatchImage(st, body) ==
    /\ channel = "Image"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = TRUE
    /\ attempt < MaxRetries
    /\ st \in {"200", "302", "400", "500"}
    /\ body \in (IF st = "200" THEN {"NonEmpty", "Empty0Bytes"} ELSE {"None"})
    /\ attempt' = attempt + 1
    /\ httpStatus' = st
    /\ imageBody' = body
    /\ IF st = "200" /\ body = "NonEmpty" THEN
           /\ outcome' = "Hashed"
           /\ cachedHash' = "ValidHash"
           /\ eventLog' = AppendEvent("CommitSuccess")
       ELSE IF st \in {"302", "400"} THEN
           /\ outcome' = "FailStop"
           /\ cachedHash' = "None"
           /\ eventLog' = AppendEvent("GuardAbortRedirect")
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ cachedHash' = "None"
           /\ eventLog' = AppendEvent("GuardAbortEmptyImage")
       ELSE
           /\ outcome' = "Pending"
           /\ cachedHash' = "None"
           /\ eventLog' = AppendEvent("RetryTransient")
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, pushoverBody,
                   visionBody, credentialsSent, checkpointCommitted>>

DispatchVision(st, body) ==
    /\ channel = "Vision"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ attempt < MaxRetries
    /\ st \in {"200", "400", "500"}
    /\ body \in (IF st = "200" THEN {"Schedule", "TopLevelError", "ImageError", "Unreadable"} ELSE {"None"})
    /\ attempt' = attempt + 1
    /\ credentialsSent' = TRUE
    /\ httpStatus' = st
    /\ visionBody' = body
    /\ IF st = "200" /\ body = "Schedule" THEN
           /\ outcome' = "Parsed"
           /\ eventLog' = AppendEvent("CommitSuccess")
       ELSE IF st = "200" /\ body = "Unreadable" THEN
           /\ outcome' = "EmptyFallback"
           /\ eventLog' = AppendEvent("CommitSuccess")
       ELSE IF st = "400" \/ (st = "200" /\ body \in {"TopLevelError", "ImageError"}) THEN
           /\ outcome' = "FailStop"
           /\ eventLog' = AppendEvent("GuardAbortVisionError")
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ eventLog' = AppendEvent("GuardAbortVisionError")
       ELSE
           /\ outcome' = "Pending"
           /\ eventLog' = AppendEvent("RetryTransient")
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, pushoverBody,
                   imageBody, cachedHash, checkpointCommitted>>

ResetRequest ==
    /\ outcome \in {"Delivered", "Hashed", "Parsed", "EmptyFallback", "FailStop"}
    /\ channel' = "Idle"
    /\ urlScheme' = "https"
    /\ urlHasCreds' = FALSE
    /\ originMatch' = TRUE
    /\ httpStatus' = "None"
    /\ pushoverBody' = "None"
    /\ imageBody' = "None"
    /\ visionBody' = "None"
    /\ attempt' = 0
    /\ credentialsSent' = FALSE
    /\ outcome' = "Idle"
    /\ cachedHash' = "None"
    /\ checkpointCommitted' = FALSE
    /\ eventLog' = AppendEvent("ResetRequest")

Next ==
    \/ \E ch \in {"Pushover", "Image", "Vision"}, sch \in Schemes,
          creds \in BOOLEAN, orig \in BOOLEAN :
          StartRequest(ch, sch, creds, orig)
    \/ GuardRejectUrl
    \/ GuardRejectUntrustedImageOrigin
    \/ \E st \in {"200", "302", "400", "500"},
          body \in {"None", "Status1", "Status0", "Malformed"} :
          DispatchPushover(st, body)
    \/ \E st \in {"200", "302", "400", "500"},
          body \in {"None", "NonEmpty", "Empty0Bytes"} :
          DispatchImage(st, body)
    \/ \E st \in {"200", "400", "500"},
          body \in {"None", "Schedule", "TopLevelError", "ImageError", "Unreadable"} :
          DispatchVision(st, body)
    \/ ResetRequest

Fairness ==
    /\ WF_vars(GuardRejectUrl)
    /\ WF_vars(GuardRejectUntrustedImageOrigin)
    /\ WF_vars(DispatchPushover("200", "Status1"))
    /\ WF_vars(DispatchImage("200", "NonEmpty"))
    /\ WF_vars(DispatchVision("200", "Schedule"))
    /\ WF_vars(ResetRequest)

Spec == Init /\ [][Next]_vars /\ Fairness

NoCredentialsOnUntrustedUrl ==
    credentialsSent => (urlScheme = "https" /\ urlHasCreds = FALSE)

NoSilentPushoverDrop ==
    checkpointCommitted => (channel = "Pushover" /\ httpStatus = "200" /\ pushoverBody = "Status1")

NoZeroByteImageHashPoisoning ==
    /\ cachedHash # "EmptyMd5"
    /\ (cachedHash = "ValidHash" => (httpStatus = "200" /\ imageBody = "NonEmpty"))

NoSwallowedVisionError ==
    (channel = "Vision" /\ visionBody \in {"TopLevelError", "ImageError"}) =>
        (outcome = "FailStop")

FatalNeverRetries ==
    (httpStatus \in {"302", "400"} \/ pushoverBody = "Status0" \/
     visionBody \in {"TopLevelError", "ImageError"}) =>
        (outcome = "FailStop")

RequestEventuallyTerminates ==
    (outcome = "Pending") ~> (outcome # "Pending")
=============================================================================
