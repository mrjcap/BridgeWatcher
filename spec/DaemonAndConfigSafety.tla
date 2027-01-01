---------------------- MODULE DaemonAndConfigSafety ----------------------
(*
REFINEMENT MAPPING
  DaemonAndConfigSafety models Get-BridgeStatusMonitor failure classification
  and ErrorAction handling, Update-BridgeStatus caller -WhatIf isolation,
  New-BridgeConfiguration schema/host/precedence validation, and Filebeat
  HTTPS guard parsing across List4, List6, and Scalar YAML hosts.

  Variables -> source state:
    configState          -> Configuration load outcome
    configTopKeys        -> Top-level JSON override key validation (BridgeWatcher/Private/New-BridgeConfiguration.ps1:L183-L196)
    configNestedKeys     -> Nested Urls/Defaults key allowlist (New-BridgeConfiguration.ps1:L248-L250)
    configScheme         -> URL scheme check (New-BridgeConfiguration.ps1:L136-L143)
    configTargetHost     -> URL host allowlist/SSRF check (New-BridgeConfiguration.ps1:L136-L171)
    cliPrecedence        -> Whether explicit CLI params beat ConfigurationPath (New-BridgeConfiguration.ps1:L416-L420)
    daemonState          -> Get-BridgeStatusMonitor loop state (BridgeWatcher/Public/Get-BridgeStatusMonitor.ps1:L303-L344)
    consecutiveFailures  -> $consecutiveFailures counter (Get-BridgeStatusMonitor.ps1:L314)
    lastErrorClass       -> Classified error ("None", "Transient", "FatalAuth", "ParamBind", "NonTermSilentlyContinue")
    crashAlertSent       -> Terminal failure alert emitted by run.ps1
    whatIfRequested      -> Caller-local $WhatIfPreference = $true (Update-BridgeStatus.ps1:L1153-L1180)
    sideEffectState      -> Observable state mutation ("Clean", "Mutated")
    fbOutput             -> Filebeat output mode
    fbHostFormat         -> YAML hosts format ("List4", "List6", "Scalar") (Docker/start-filebeat.sh:L25-L66)
    fbYamlScheme         -> Scheme in hosts entry
    fbYamlProto          -> protocol: setting in Filebeat YAML
    fbEnvProto           -> ELASTICSEARCH_PROTOCOL env var
    fbState              -> Sidecar start outcome

  Atomic actions -> source ranges:
    LoadConfig                  -> New-BridgeConfiguration.ps1:L136-L254, L416-L420
    PollSuccess                 -> Get-BridgeStatusMonitor.ps1:L311-L314
    PollTransientFailure        -> Get-BridgeStatusMonitor.ps1:L315-L334
    PollSilentNonTermError      -> Get-BridgeStatusMonitor.ps1:L190-L200, L311-L314
    PollFatalAuthFailure        -> Get-BridgeStatusMonitor.ps1:L316 (lacks FatalAuth fast-fail)
    PollParameterBindingFailure -> Get-BridgeStatusMonitor.ps1:L316-L318
    InvokeUpdateWithWhatIf      -> Update-BridgeStatus.ps1:L1153-L1180
    StartFilebeat               -> Docker/start-filebeat.sh:L25-L66
    ResetAll                    -> Quiescent cycle reset

  External boundary assumptions:
    - Live Filebeat scalar/6-space bypass and PS7 caller-preference isolation are empirically proven in spec/verify.mjs --prove-claims.
*)
EXTENDS Integers

CONSTANTS
    MaxFailures,
    GuardParseScalarAndIndentedHosts,
    GuardValidateNestedKeysAndSsrfHost,
    GuardCliOverridesConfigFile,
    GuardCaptureSilentlyContinueErrors,
    GuardFastFailFatalAuth,
    GuardHonorCallerWhatIf

VARIABLES
    configState,
    configTopKeys,
    configNestedKeys,
    configScheme,
    configTargetHost,
    cliPrecedence,
    daemonState,
    consecutiveFailures,
    lastErrorClass,
    crashAlertSent,
    whatIfRequested,
    sideEffectState,
    fbOutput,
    fbHostFormat,
    fbYamlScheme,
    fbYamlProto,
    fbEnvProto,
    fbState

vars == <<configState, configTopKeys, configNestedKeys, configScheme,
          configTargetHost, cliPrecedence, daemonState, consecutiveFailures,
          lastErrorClass, crashAlertSent, whatIfRequested, sideEffectState,
          fbOutput, fbHostFormat, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

ConfigStates == {"Unloaded", "Valid", "Rejected"}
TopKeys == {"ValidOnly", "UnknownKey"}
NestedKeys == {"Valid", "UnknownNested"}
Schemes == {"https", "http"}
TargetHosts == {"Trusted", "SsrfInternal"}
CliStates == {"Preserved", "Clobbered"}
DaemonStates == {"Stopped", "Running", "Halted"}
ErrorClasses == {"None", "Transient", "FatalAuth", "ParamBind", "NonTermSilentlyContinue"}
SideEffects == {"Clean", "Mutated"}
FbOutputs == {"Logstash", "EsEnabled", "EsDisabled"}
FbHostFormats == {"List4", "List6", "Scalar"}
YamlHostSchemes == {"https", "http", "schemeless"}
YamlProtos == {"none", "https", "http"}
FbStates == {"Stopped", "Started", "Rejected"}

TypeOK ==
    /\ configState \in ConfigStates
    /\ configTopKeys \in TopKeys
    /\ configNestedKeys \in NestedKeys
    /\ configScheme \in Schemes
    /\ configTargetHost \in TargetHosts
    /\ cliPrecedence \in CliStates
    /\ daemonState \in DaemonStates
    /\ consecutiveFailures \in 0..MaxFailures
    /\ lastErrorClass \in ErrorClasses
    /\ crashAlertSent \in BOOLEAN
    /\ whatIfRequested \in BOOLEAN
    /\ sideEffectState \in SideEffects
    /\ fbOutput \in FbOutputs
    /\ fbHostFormat \in FbHostFormats
    /\ fbYamlScheme \in YamlHostSchemes
    /\ fbYamlProto \in YamlProtos
    /\ fbEnvProto \in Schemes
    /\ fbState \in FbStates

Init ==
    /\ configState = "Unloaded"
    /\ configTopKeys = "ValidOnly"
    /\ configNestedKeys = "Valid"
    /\ configScheme = "https"
    /\ configTargetHost = "Trusted"
    /\ cliPrecedence = "Preserved"
    /\ daemonState = "Stopped"
    /\ consecutiveFailures = 0
    /\ lastErrorClass = "None"
    /\ crashAlertSent = FALSE
    /\ whatIfRequested = FALSE
    /\ sideEffectState = "Clean"
    /\ fbOutput = "Logstash"
    /\ fbHostFormat = "List4"
    /\ fbYamlScheme = "https"
    /\ fbYamlProto = "none"
    /\ fbEnvProto = "https"
    /\ fbState = "Stopped"

LoadConfig(tk, nk, sch, tgt, hasCli) ==
    /\ configState = "Unloaded"
    /\ tk \in TopKeys
    /\ nk \in NestedKeys
    /\ sch \in Schemes
    /\ tgt \in TargetHosts
    /\ hasCli \in BOOLEAN
    /\ configTopKeys' = tk
    /\ configNestedKeys' = nk
    /\ configScheme' = sch
    /\ configTargetHost' = tgt
    /\ IF tk = "UnknownKey" \/ sch # "https"
          \/ (GuardValidateNestedKeysAndSsrfHost /\ (nk = "UnknownNested" \/ tgt = "SsrfInternal"))
       THEN /\ configState' = "Rejected"
            /\ daemonState' = "Stopped"
            /\ cliPrecedence' = "Preserved"
       ELSE /\ configState' = "Valid"
            /\ daemonState' = "Running"
            /\ cliPrecedence' = IF hasCli /\ ~GuardCliOverridesConfigFile THEN "Clobbered" ELSE "Preserved"
    /\ UNCHANGED <<consecutiveFailures, lastErrorClass, crashAlertSent,
                   whatIfRequested, sideEffectState, fbOutput, fbHostFormat,
                   fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollSuccess ==
    /\ daemonState = "Running"
    /\ consecutiveFailures' = 0
    /\ lastErrorClass' = "None"
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, daemonState, crashAlertSent,
                   whatIfRequested, sideEffectState, fbOutput, fbHostFormat,
                   fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollTransientFailure ==
    /\ daemonState = "Running"
    /\ consecutiveFailures < MaxFailures
    /\ lastErrorClass' = "Transient"
    /\ IF consecutiveFailures + 1 = MaxFailures
       THEN /\ consecutiveFailures' = MaxFailures
            /\ daemonState' = "Halted"
            /\ crashAlertSent' = TRUE
       ELSE /\ consecutiveFailures' = consecutiveFailures + 1
            /\ daemonState' = "Running"
            /\ crashAlertSent' = FALSE
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, whatIfRequested, sideEffectState,
                   fbOutput, fbHostFormat, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollSilentNonTermError ==
    /\ daemonState = "Running"
    /\ consecutiveFailures > 0
    /\ consecutiveFailures < MaxFailures
    /\ lastErrorClass' = "NonTermSilentlyContinue"
    /\ IF GuardCaptureSilentlyContinueErrors
       THEN /\ consecutiveFailures' = consecutiveFailures + 1
            /\ daemonState' = IF consecutiveFailures + 1 = MaxFailures THEN "Halted" ELSE "Running"
            /\ crashAlertSent' = (consecutiveFailures + 1 = MaxFailures)
       ELSE /\ consecutiveFailures' = 0
            /\ daemonState' = "Running"
            /\ crashAlertSent' = FALSE
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, whatIfRequested, sideEffectState,
                   fbOutput, fbHostFormat, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollFatalAuthFailure ==
    /\ daemonState = "Running"
    /\ consecutiveFailures < MaxFailures
    /\ lastErrorClass' = "FatalAuth"
    /\ IF GuardFastFailFatalAuth
       THEN /\ daemonState' = "Halted"
            /\ crashAlertSent' = TRUE
            /\ consecutiveFailures' = consecutiveFailures + 1
       ELSE /\ daemonState' = "Running"
            /\ crashAlertSent' = FALSE
            /\ consecutiveFailures' = consecutiveFailures + 1
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, whatIfRequested, sideEffectState,
                   fbOutput, fbHostFormat, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollParameterBindingFailure ==
    /\ daemonState = "Running"
    /\ lastErrorClass' = "ParamBind"
    /\ daemonState' = "Halted"
    /\ crashAlertSent' = TRUE
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, consecutiveFailures,
                   whatIfRequested, sideEffectState, fbOutput, fbHostFormat,
                   fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

InvokeUpdateWithWhatIf ==
    /\ daemonState = "Running"
    /\ whatIfRequested' = TRUE
    /\ sideEffectState' = IF GuardHonorCallerWhatIf THEN "Clean" ELSE "Mutated"
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, daemonState, consecutiveFailures,
                   lastErrorClass, crashAlertSent, fbOutput, fbHostFormat,
                   fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

EsYamlIsHttps(ys, yp) ==
    /\ yp # "http"
    /\ (ys = "https" \/ (ys = "schemeless" /\ yp = "https"))

EsHostGuardPasses(fmt, ys, yp, ep) ==
    IF ~GuardParseScalarAndIndentedHosts /\ fmt \in {"List6", "Scalar"} /\ yp = "https" /\ ep = "https"
    THEN TRUE
    ELSE EsYamlIsHttps(ys, yp) /\ ep = "https"

StartFilebeat(outMode, fmt, yamlSch, yamlProto, envProto) ==
    /\ fbState = "Stopped"
    /\ outMode \in FbOutputs
    /\ fmt \in (IF outMode = "EsEnabled" THEN FbHostFormats ELSE {"List4"})
    /\ yamlSch \in (IF outMode = "EsEnabled" THEN YamlHostSchemes ELSE {"https"})
    /\ yamlProto \in (IF outMode = "EsEnabled" THEN YamlProtos ELSE {"none"})
    /\ envProto \in (IF outMode = "EsEnabled" THEN Schemes ELSE {"https"})
    /\ fbOutput' = outMode
    /\ fbHostFormat' = fmt
    /\ fbYamlScheme' = yamlSch
    /\ fbYamlProto' = yamlProto
    /\ fbEnvProto' = envProto
    /\ IF outMode = "EsEnabled" /\ ~EsHostGuardPasses(fmt, yamlSch, yamlProto, envProto)
       THEN fbState' = "Rejected"
       ELSE fbState' = "Started"
    /\ UNCHANGED <<configState, configTopKeys, configNestedKeys, configScheme,
                   configTargetHost, cliPrecedence, daemonState, consecutiveFailures,
                   lastErrorClass, crashAlertSent, whatIfRequested, sideEffectState>>

ResetAll ==
    /\ (configState = "Rejected" \/ daemonState = "Halted")
    /\ fbState \in {"Started", "Rejected"}
    /\ configState' = "Unloaded"
    /\ configTopKeys' = "ValidOnly"
    /\ configNestedKeys' = "Valid"
    /\ configScheme' = "https"
    /\ configTargetHost' = "Trusted"
    /\ cliPrecedence' = "Preserved"
    /\ daemonState' = "Stopped"
    /\ consecutiveFailures' = 0
    /\ lastErrorClass' = "None"
    /\ crashAlertSent' = FALSE
    /\ whatIfRequested' = FALSE
    /\ sideEffectState' = "Clean"
    /\ fbOutput' = "Logstash"
    /\ fbHostFormat' = "List4"
    /\ fbYamlScheme' = "https"
    /\ fbYamlProto' = "none"
    /\ fbEnvProto' = "https"
    /\ fbState' = "Stopped"

Next ==
    \/ \E tk \in TopKeys, nk \in NestedKeys, sch \in Schemes, tgt \in TargetHosts, hasCli \in BOOLEAN :
          LoadConfig(tk, nk, sch, tgt, hasCli)
    \/ PollSuccess
    \/ PollTransientFailure
    \/ PollSilentNonTermError
    \/ PollFatalAuthFailure
    \/ PollParameterBindingFailure
    \/ InvokeUpdateWithWhatIf
    \/ \E o \in FbOutputs, f \in FbHostFormats, ys \in YamlHostSchemes, yp \in YamlProtos, ep \in Schemes :
          StartFilebeat(o, f, ys, yp, ep)
    \/ ResetAll

Fairness ==
    /\ WF_vars(LoadConfig("ValidOnly", "Valid", "https", "Trusted", FALSE))
    /\ WF_vars(PollTransientFailure)
    /\ WF_vars(StartFilebeat("EsEnabled", "List4", "https", "none", "https"))
    /\ WF_vars(ResetAll)

Spec == Init /\ [][Next]_vars /\ Fairness

NoSilentUnknownConfigKey ==
    (configTopKeys = "UnknownKey") => (configState # "Valid" /\ daemonState # "Running")

NoUnknownOrSsrfConfigStart ==
    (configNestedKeys = "UnknownNested" \/ configTargetHost = "SsrfInternal") =>
        (configState # "Valid" /\ daemonState # "Running")

NoPlaintextConfigStart ==
    (configScheme = "http") => (configState # "Valid" /\ daemonState # "Running")

CliOverridesPreserved ==
    cliPrecedence = "Preserved"

ParamBindHaltsImmediately ==
    (lastErrorClass = "ParamBind") => (daemonState = "Halted" /\ crashAlertSent = TRUE)

FatalErrorHaltsImmediately ==
    (lastErrorClass = "FatalAuth") => (daemonState = "Halted" /\ crashAlertSent = TRUE)

ErrorNeverResetsFailureCount ==
    (lastErrorClass = "NonTermSilentlyContinue") => (consecutiveFailures > 0)

WhatIfNeverMutates ==
    whatIfRequested => (sideEffectState = "Clean")

ThresholdTriggersCrashAlert ==
    (consecutiveFailures = MaxFailures) => (daemonState = "Halted" /\ crashAlertSent = TRUE)

NoPlaintextElasticsearchStart ==
    (fbOutput = "EsEnabled" /\ fbState = "Started") =>
        (EsYamlIsHttps(fbYamlScheme, fbYamlProto) /\ fbEnvProto = "https")

SidecarAlwaysDecides ==
    (fbState = "Stopped") ~> (fbState \in {"Started", "Rejected"})

NotFilebeatRejectedWitness ==
    ~(fbState = "Rejected")

NotDaemonHaltedWitness ==
    ~(daemonState = "Halted")
=============================================================================
