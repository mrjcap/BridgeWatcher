---------------------- MODULE PushoverAndOcrFailStop ----------------------
(*
REFINEMENT MAPPING
  PushoverAndOcrFailStop models outbound HTTPS origin/credential isolation,
  MaximumRedirection = 0 redirect fail-stop across all 4 HTTP clients,
  Debug-stream credential redaction, MIME/magic-byte validation for images,
  Google Vision HTTP 200 transient gRPC retries, total response-body timeout,
  and Pushover fallback URL sanitization.

  Variables -> source state:
    channel              -> Active HTTP client ("StatusHtml", "Pushover", "Image", "Vision")
    urlScheme/urlHasCreds-> Test-BridgeHttpsUrl (BridgeWatcher/Private/New-BridgeConfiguration.ps1:L136-L171)
    originMatch          -> Resolve-BridgeTrustedImageUrl (BridgeWatcher/Private/Get-BridgeStatusObject.ps1:L341-L369)
    debugEnabled         -> Caller $DebugPreference = 'Continue' (Invoke-BridgeOCRRequest.ps1:L105-L126, Send-BridgePushoverRequest.ps1:L85-L98)
    debugStreamContent   -> PowerShell Debug stream payload emitted by WebRequestPSCmdlet
    httpStatus           -> HTTP response status ("None", "200", "302", "400", "500", "BodyStall")
    pushoverBody         -> Pushover JSON payload status
    imageBody            -> Image response body class ("NonEmpty", "Empty0Bytes", "HtmlNonImage")
    visionBody           -> Vision JSON payload class ("Schedule", "TopLevelError", "ImageError", "GrpcTransient", "Unreadable")
    attempt              -> Retry loop counter (1..MaxRetries)
    credentialsSent      -> Whether outbound credentials were transmitted
    outcome              -> Request lifecycle outcome
    cachedHash           -> Cached image hash class in $script:BridgeImageHashByUrl
    checkpointCommitted  -> Whether caller treats Pushover delivery as succeeded
    fallbackMsgUrl       -> URL embedded inside Pushover OCR fallback message (Invoke-BridgeClosedNotification.ps1:L226-L230)

  Atomic actions -> source ranges:
    StartRequest                    -> Get-BridgeStatus.ps1:L25, Get-BridgeStatusObject.ps1:L225, Invoke-BridgeOCRRequest.ps1:L122, Send-BridgePushoverRequest.ps1:L93
    GuardRejectUrl                  -> New-BridgeConfiguration.ps1:L136-L171
    GuardRejectUntrustedImageOrigin -> Get-BridgeStatusObject.ps1:L341-L369
    DispatchStatusHtml              -> Get-BridgeStatus.ps1:L27-L44
    DispatchPushover                -> Send-BridgePushoverRequest.ps1:L85-L112
    DispatchImage                   -> Get-BridgeStatusObject.ps1:L176-L254
    DispatchVision                  -> Invoke-BridgeOCRRequest.ps1:L105-L139, ConvertFrom-BridgeOCRResult.ps1:L149-L177
    ResetRequest                    -> Quiescent request reset

  External boundary assumptions:
    - Real TCP Slowloris stalling and WebRequestPSCmdlet Debug output are reproduced live in spec/verify.mjs --prove-claims.
*)
EXTENDS Integers

CONSTANTS
    MaxRetries,
    GuardFatal3xxAllChannels,
    GuardNoDebugSecretLeak,
    GuardRetryVisionGrpcTransient,
    GuardMimeMagicValidated,
    GuardTotalBodyTimeout,
    GuardSanitizeFallbackUrl

VARIABLES
    channel,
    urlScheme,
    urlHasCreds,
    originMatch,
    debugEnabled,
    debugStreamContent,
    httpStatus,
    pushoverBody,
    imageBody,
    visionBody,
    attempt,
    credentialsSent,
    outcome,
    cachedHash,
    checkpointCommitted,
    fallbackMsgUrl

vars == <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
          debugStreamContent, httpStatus, pushoverBody, imageBody, visionBody,
          attempt, credentialsSent, outcome, cachedHash, checkpointCommitted,
          fallbackMsgUrl>>

Channels == {"Idle", "StatusHtml", "Pushover", "Image", "Vision"}
Schemes == {"https", "http"}
DebugContents == {"None", "Redacted", "Credentials"}
HttpStatuses == {"None", "200", "302", "400", "500", "BodyStall"}
PushoverBodies == {"None", "Status1", "Status0", "Malformed"}
ImageBodies == {"None", "NonEmpty", "Empty0Bytes", "HtmlNonImage"}
VisionBodies == {"None", "Schedule", "TopLevelError", "ImageError", "GrpcTransient", "Unreadable"}
Outcomes == {"Idle", "Pending", "Delivered", "Hashed", "Parsed", "EmptyFallback", "FailStop"}
Hashes == {"None", "ValidHash", "EmptyMd5", "InvalidMimeHash"}
FallbackUrls == {"None", "Sanitized", "RawCreds"}

TypeOK ==
    /\ channel \in Channels
    /\ urlScheme \in Schemes
    /\ urlHasCreds \in BOOLEAN
    /\ originMatch \in BOOLEAN
    /\ debugEnabled \in BOOLEAN
    /\ debugStreamContent \in DebugContents
    /\ httpStatus \in HttpStatuses
    /\ pushoverBody \in PushoverBodies
    /\ imageBody \in ImageBodies
    /\ visionBody \in VisionBodies
    /\ attempt \in 0..MaxRetries
    /\ credentialsSent \in BOOLEAN
    /\ outcome \in Outcomes
    /\ cachedHash \in Hashes
    /\ checkpointCommitted \in BOOLEAN
    /\ fallbackMsgUrl \in FallbackUrls

Init ==
    /\ channel = "Idle"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = TRUE
    /\ debugEnabled = FALSE
    /\ debugStreamContent = "None"
    /\ httpStatus = "None"
    /\ pushoverBody = "None"
    /\ imageBody = "None"
    /\ visionBody = "None"
    /\ attempt = 0
    /\ credentialsSent = FALSE
    /\ outcome = "Idle"
    /\ cachedHash = "None"
    /\ checkpointCommitted = FALSE
    /\ fallbackMsgUrl = "None"

StartRequest(ch, sch, creds, orig, dbg) ==
    /\ channel = "Idle"
    /\ ch \in {"StatusHtml", "Pushover", "Image", "Vision"}
    /\ sch \in Schemes
    /\ creds \in BOOLEAN
    /\ orig \in BOOLEAN
    /\ dbg \in BOOLEAN
    /\ channel' = ch
    /\ urlScheme' = sch
    /\ urlHasCreds' = creds
    /\ originMatch' = orig
    /\ debugEnabled' = dbg
    /\ debugStreamContent' = "None"
    /\ httpStatus' = "None"
    /\ pushoverBody' = "None"
    /\ imageBody' = "None"
    /\ visionBody' = "None"
    /\ attempt' = 0
    /\ credentialsSent' = FALSE
    /\ outcome' = "Pending"
    /\ cachedHash' = "None"
    /\ checkpointCommitted' = FALSE
    /\ fallbackMsgUrl' = "None"

GuardRejectUrl ==
    /\ outcome = "Pending"
    /\ attempt = 0
    /\ (urlScheme # "https" \/ urlHasCreds = TRUE)
    /\ outcome' = "FailStop"
    /\ credentialsSent' = FALSE
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   debugStreamContent, httpStatus, pushoverBody, imageBody,
                   visionBody, attempt, cachedHash, checkpointCommitted, fallbackMsgUrl>>

GuardRejectUntrustedImageOrigin ==
    /\ channel = "Image"
    /\ outcome = "Pending"
    /\ attempt = 0
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = FALSE
    /\ outcome' = "FailStop"
    /\ credentialsSent' = FALSE
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   debugStreamContent, httpStatus, pushoverBody, imageBody,
                   visionBody, attempt, cachedHash, checkpointCommitted, fallbackMsgUrl>>

DispatchStatusHtml(st) ==
    /\ channel = "StatusHtml"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ attempt < MaxRetries
    /\ httpStatus # "BodyStall"
    /\ st \in {"200", "302", "400", "500", "BodyStall"}
    /\ httpStatus' = st
    /\ IF st = "BodyStall" /\ ~GuardTotalBodyTimeout
       THEN /\ attempt' = attempt
            /\ outcome' = "Pending"
       ELSE /\ attempt' = attempt + 1
            /\ IF st = "200" THEN outcome' = "Parsed"
               ELSE IF st = "400" \/ (st = "302" /\ GuardFatal3xxAllChannels) THEN outcome' = "FailStop"
               ELSE IF attempt + 1 = MaxRetries THEN outcome' = "FailStop"
               ELSE outcome' = "Pending"
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   debugStreamContent, pushoverBody, imageBody, visionBody,
                   credentialsSent, cachedHash, checkpointCommitted, fallbackMsgUrl>>

WaitStalledBody ==
    /\ channel = "StatusHtml"
    /\ outcome = "Pending"
    /\ httpStatus = "BodyStall"
    /\ IF GuardTotalBodyTimeout
       THEN /\ attempt < MaxRetries
            /\ attempt' = attempt + 1
            /\ outcome' = IF attempt + 1 = MaxRetries THEN "FailStop" ELSE "Pending"
       ELSE /\ attempt' = attempt
            /\ outcome' = "Pending"
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   debugStreamContent, httpStatus, pushoverBody, imageBody,
                   visionBody, credentialsSent, cachedHash,
                   checkpointCommitted, fallbackMsgUrl>>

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
    /\ debugStreamContent' = IF debugEnabled /\ ~GuardNoDebugSecretLeak
                             THEN "Credentials"
                             ELSE IF debugEnabled THEN "Redacted" ELSE "None"
    /\ httpStatus' = st
    /\ pushoverBody' = body
    /\ IF st = "200" /\ body = "Status1" THEN
           /\ outcome' = "Delivered"
           /\ checkpointCommitted' = TRUE
       ELSE IF st = "400" \/ (st = "302" /\ GuardFatal3xxAllChannels) \/ (st = "200" /\ body = "Status0") THEN
           /\ outcome' = "FailStop"
           /\ checkpointCommitted' = FALSE
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ checkpointCommitted' = FALSE
       ELSE
           /\ outcome' = "Pending"
           /\ checkpointCommitted' = FALSE
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   imageBody, visionBody, cachedHash, fallbackMsgUrl>>

DispatchImage(st, body) ==
    /\ channel = "Image"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ originMatch = TRUE
    /\ attempt < MaxRetries
    /\ st \in {"200", "302", "400", "500"}
    /\ body \in (IF st = "200" THEN {"NonEmpty", "Empty0Bytes", "HtmlNonImage"} ELSE {"None"})
    /\ attempt' = attempt + 1
    /\ httpStatus' = st
    /\ imageBody' = body
    /\ IF st = "200" /\ body = "NonEmpty" THEN
           /\ outcome' = "Hashed"
           /\ cachedHash' = "ValidHash"
       ELSE IF st = "200" /\ body = "HtmlNonImage" THEN
           IF GuardMimeMagicValidated
           THEN /\ outcome' = "FailStop"
                /\ cachedHash' = "None"
           ELSE /\ outcome' = "Hashed"
                /\ cachedHash' = "InvalidMimeHash"
       ELSE IF st \in {"302", "400"} THEN
           /\ outcome' = "FailStop"
           /\ cachedHash' = "None"
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ cachedHash' = "None"
       ELSE
           /\ outcome' = "Pending"
           /\ cachedHash' = "None"
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   debugStreamContent, pushoverBody, visionBody,
                   credentialsSent, checkpointCommitted, fallbackMsgUrl>>

DispatchVision(st, body) ==
    /\ channel = "Vision"
    /\ outcome = "Pending"
    /\ urlScheme = "https"
    /\ urlHasCreds = FALSE
    /\ attempt < MaxRetries
    /\ st \in {"200", "302", "400", "500"}
    /\ body \in (IF st = "200" THEN {"Schedule", "TopLevelError", "ImageError", "GrpcTransient", "Unreadable"} ELSE {"None"})
    /\ attempt' = attempt + 1
    /\ credentialsSent' = TRUE
    /\ debugStreamContent' = IF debugEnabled /\ ~GuardNoDebugSecretLeak
                             THEN "Credentials"
                             ELSE IF debugEnabled THEN "Redacted" ELSE "None"
    /\ httpStatus' = st
    /\ visionBody' = body
    /\ IF st = "200" /\ body = "Schedule" THEN
           /\ outcome' = "Parsed"
           /\ fallbackMsgUrl' = "None"
       ELSE IF st = "200" /\ body = "Unreadable" THEN
           /\ outcome' = "EmptyFallback"
           /\ fallbackMsgUrl' = IF GuardSanitizeFallbackUrl THEN "Sanitized" ELSE "RawCreds"
       ELSE IF st = "200" /\ body = "GrpcTransient" THEN
           IF GuardRetryVisionGrpcTransient /\ attempt + 1 < MaxRetries
           THEN /\ outcome' = "Pending"
                /\ fallbackMsgUrl' = "None"
           ELSE /\ outcome' = "FailStop"
                /\ fallbackMsgUrl' = IF GuardSanitizeFallbackUrl THEN "Sanitized" ELSE "RawCreds"
       ELSE IF st = "400" \/ (st = "302" /\ GuardFatal3xxAllChannels) \/ (st = "200" /\ body \in {"TopLevelError", "ImageError"}) THEN
           /\ outcome' = "FailStop"
           /\ fallbackMsgUrl' = IF GuardSanitizeFallbackUrl THEN "Sanitized" ELSE "RawCreds"
       ELSE IF attempt + 1 = MaxRetries THEN
           /\ outcome' = "FailStop"
           /\ fallbackMsgUrl' = IF GuardSanitizeFallbackUrl THEN "Sanitized" ELSE "RawCreds"
       ELSE
           /\ outcome' = "Pending"
           /\ fallbackMsgUrl' = "None"
    /\ UNCHANGED <<channel, urlScheme, urlHasCreds, originMatch, debugEnabled,
                   pushoverBody, imageBody, cachedHash, checkpointCommitted>>

ResetRequest ==
    /\ outcome \in {"Delivered", "Hashed", "Parsed", "EmptyFallback", "FailStop"}
    /\ channel' = "Idle"
    /\ urlScheme' = "https"
    /\ urlHasCreds' = FALSE
    /\ originMatch' = TRUE
    /\ debugEnabled' = FALSE
    /\ debugStreamContent' = "None"
    /\ httpStatus' = "None"
    /\ pushoverBody' = "None"
    /\ imageBody' = "None"
    /\ visionBody' = "None"
    /\ attempt' = 0
    /\ credentialsSent' = FALSE
    /\ outcome' = "Idle"
    /\ cachedHash' = "None"
    /\ checkpointCommitted' = FALSE
    /\ fallbackMsgUrl' = "None"

Next ==
    \/ \E ch \in {"StatusHtml", "Pushover", "Image", "Vision"}, sch \in Schemes,
          creds \in BOOLEAN, orig \in BOOLEAN, dbg \in BOOLEAN :
          StartRequest(ch, sch, creds, orig, dbg)
    \/ GuardRejectUrl
    \/ GuardRejectUntrustedImageOrigin
    \/ \E st \in {"200", "302", "400", "500", "BodyStall"} :
          DispatchStatusHtml(st)
    \/ WaitStalledBody
    \/ \E st \in {"200", "302", "400", "500"},
          body \in {"None", "Status1", "Status0", "Malformed"} :
          DispatchPushover(st, body)
    \/ \E st \in {"200", "302", "400", "500"},
          body \in {"None", "NonEmpty", "Empty0Bytes", "HtmlNonImage"} :
          DispatchImage(st, body)
    \/ \E st \in {"200", "302", "400", "500"},
          body \in {"None", "Schedule", "TopLevelError", "ImageError", "GrpcTransient", "Unreadable"} :
          DispatchVision(st, body)
    \/ ResetRequest

Fairness ==
    /\ WF_vars(GuardRejectUrl)
    /\ WF_vars(GuardRejectUntrustedImageOrigin)
    /\ WF_vars(DispatchStatusHtml("200"))
    /\ WF_vars(WaitStalledBody)
    /\ WF_vars(DispatchPushover("200", "Status1"))
    /\ WF_vars(DispatchImage("200", "NonEmpty"))
    /\ WF_vars(DispatchVision("200", "Schedule"))
    /\ WF_vars(ResetRequest)

Spec == Init /\ [][Next]_vars /\ Fairness

NoCredentialsOnUntrustedUrl ==
    credentialsSent => (urlScheme = "https" /\ urlHasCreds = FALSE)

NoCredentialsInDebugStream ==
    debugStreamContent # "Credentials"

NoRawCredUrlInFallbackPush ==
    fallbackMsgUrl # "RawCreds"

NoSilentPushoverDrop ==
    checkpointCommitted => (channel = "Pushover" /\ httpStatus = "200" /\ pushoverBody = "Status1")

NoInvalidImageHashPoisoning ==
    /\ cachedHash # "EmptyMd5"
    /\ cachedHash # "InvalidMimeHash"
    /\ (cachedHash = "ValidHash" => (httpStatus = "200" /\ imageBody = "NonEmpty"))

NoSwallowedVisionError ==
    (channel = "Vision" /\ visionBody \in {"TopLevelError", "ImageError"}) =>
        (outcome = "FailStop")

VisionTransientRetriesBeforeFail ==
    (channel = "Vision" /\ httpStatus = "200" /\ visionBody = "GrpcTransient" /\ attempt < MaxRetries) =>
        (outcome = "Pending")

FatalNeverRetries ==
    (httpStatus \in {"302", "400"} \/ pushoverBody = "Status0" \/
     visionBody \in {"TopLevelError", "ImageError"}) =>
        (outcome = "FailStop")

RequestEventuallyTerminates ==
    (outcome = "Pending") ~> (outcome # "Pending")

NotVisionTransientPendingWitness ==
    ~(channel = "Vision" /\ httpStatus = "200" /\ visionBody = "GrpcTransient" /\ outcome = "Pending")

NotPushoverFailStopWitness ==
    ~(channel = "Pushover" /\ outcome = "FailStop")
=============================================================================
