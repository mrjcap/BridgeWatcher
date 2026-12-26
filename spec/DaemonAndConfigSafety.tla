---------------------- MODULE DaemonAndConfigSafety ----------------------
EXTENDS Integers, Sequences

CONSTANTS MaxFailures, MaxLogLen

VARIABLES
    configState,
    configTopKeys,
    configScheme,
    daemonState,
    consecutiveFailures,
    lastErrorClass,
    crashAlertSent,
    fbOutput,
    fbYamlScheme,
    fbYamlProto,
    fbEnvProto,
    fbState,
    eventLog

vars == <<configState, configTopKeys, configScheme, daemonState,
          consecutiveFailures, lastErrorClass, crashAlertSent,
          fbOutput, fbYamlScheme, fbYamlProto, fbEnvProto, fbState, eventLog>>

ConfigStates == {"Unloaded", "Valid", "Rejected"}
TopKeys == {"ValidOnly", "UnknownKey"}
Schemes == {"https", "http"}
YamlHostSchemes == {"https", "http", "schemeless"}
YamlProtos == {"none", "https", "http"}
DaemonStates == {"Stopped", "Running", "Halted"}
ErrorClasses == {"None", "Transient", "ParamBind"}
FbOutputs == {"Logstash", "EsEnabled", "EsDisabled"}
FbStates == {"Stopped", "Started", "Rejected"}
Events == {
    "ConfigLoaded", "GuardAbortConfigKey", "GuardAbortConfigScheme",
    "PollOk", "PollFailTransient", "GuardAbortParamBind",
    "HaltAndAlert", "FbStartOk", "GuardAbortFbPlaintext", "ResetAll"
}

AppendEvent(e) ==
    IF Len(eventLog) < MaxLogLen
    THEN Append(eventLog, e)
    ELSE Append(Tail(eventLog), e)

TypeOK ==
    /\ configState \in ConfigStates
    /\ configTopKeys \in TopKeys
    /\ configScheme \in Schemes
    /\ daemonState \in DaemonStates
    /\ consecutiveFailures \in 0..MaxFailures
    /\ lastErrorClass \in ErrorClasses
    /\ crashAlertSent \in BOOLEAN
    /\ fbOutput \in FbOutputs
    /\ fbYamlScheme \in YamlHostSchemes
    /\ fbYamlProto \in YamlProtos
    /\ fbEnvProto \in Schemes
    /\ fbState \in FbStates
    /\ eventLog \in Seq(Events)

Init ==
    /\ configState = "Unloaded"
    /\ configTopKeys = "ValidOnly"
    /\ configScheme = "https"
    /\ daemonState = "Stopped"
    /\ consecutiveFailures = 0
    /\ lastErrorClass = "None"
    /\ crashAlertSent = FALSE
    /\ fbOutput = "Logstash"
    /\ fbYamlScheme = "https"
    /\ fbYamlProto = "none"
    /\ fbEnvProto = "https"
    /\ fbState = "Stopped"
    /\ eventLog = << >>

LoadConfig(tk, sch) ==
    /\ configState = "Unloaded"
    /\ tk \in TopKeys
    /\ sch \in Schemes
    /\ configTopKeys' = tk
    /\ configScheme' = sch
    /\ IF tk = "UnknownKey" THEN
           /\ configState' = "Rejected"
           /\ daemonState' = "Stopped"
           /\ eventLog' = AppendEvent("GuardAbortConfigKey")
       ELSE IF sch # "https" THEN
           /\ configState' = "Rejected"
           /\ daemonState' = "Stopped"
           /\ eventLog' = AppendEvent("GuardAbortConfigScheme")
       ELSE
           /\ configState' = "Valid"
           /\ daemonState' = "Running"
           /\ eventLog' = AppendEvent("ConfigLoaded")
    /\ UNCHANGED <<consecutiveFailures, lastErrorClass, crashAlertSent,
                   fbOutput, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollSuccess ==
    /\ daemonState = "Running"
    /\ consecutiveFailures' = 0
    /\ lastErrorClass' = "None"
    /\ eventLog' = AppendEvent("PollOk")
    /\ UNCHANGED <<configState, configTopKeys, configScheme, daemonState,
                   crashAlertSent, fbOutput, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollTransientFailure ==
    /\ daemonState = "Running"
    /\ consecutiveFailures < MaxFailures
    /\ lastErrorClass' = "Transient"
    /\ IF consecutiveFailures + 1 = MaxFailures THEN
           /\ consecutiveFailures' = MaxFailures
           /\ daemonState' = "Halted"
           /\ crashAlertSent' = TRUE
           /\ eventLog' = AppendEvent("HaltAndAlert")
       ELSE
           /\ consecutiveFailures' = consecutiveFailures + 1
           /\ daemonState' = "Running"
           /\ crashAlertSent' = FALSE
           /\ eventLog' = AppendEvent("PollFailTransient")
    /\ UNCHANGED <<configState, configTopKeys, configScheme,
                   fbOutput, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

PollParameterBindingFailure ==
    /\ daemonState = "Running"
    /\ lastErrorClass' = "ParamBind"
    /\ daemonState' = "Halted"
    /\ crashAlertSent' = TRUE
    /\ eventLog' = AppendEvent("GuardAbortParamBind")
    /\ UNCHANGED <<configState, configTopKeys, configScheme, consecutiveFailures,
                   fbOutput, fbYamlScheme, fbYamlProto, fbEnvProto, fbState>>

EsYamlIsHttps(ys, yp) ==
    /\ yp # "http"
    /\ (ys = "https" \/ (ys = "schemeless" /\ yp = "https"))

StartFilebeat(outMode, yamlSch, yamlProto, envProto) ==
    /\ fbState = "Stopped"
    /\ outMode \in FbOutputs
    /\ yamlSch \in (IF outMode = "EsEnabled" THEN YamlHostSchemes ELSE {"https"})
    /\ yamlProto \in (IF outMode = "EsEnabled" THEN YamlProtos ELSE {"none"})
    /\ envProto \in (IF outMode = "EsEnabled" THEN Schemes ELSE {"https"})
    /\ fbOutput' = outMode
    /\ fbYamlScheme' = yamlSch
    /\ fbYamlProto' = yamlProto
    /\ fbEnvProto' = envProto
    /\ IF outMode = "EsEnabled" /\ (~EsYamlIsHttps(yamlSch, yamlProto) \/ envProto # "https") THEN
           /\ fbState' = "Rejected"
           /\ eventLog' = AppendEvent("GuardAbortFbPlaintext")
       ELSE
           /\ fbState' = "Started"
           /\ eventLog' = AppendEvent("FbStartOk")
    /\ UNCHANGED <<configState, configTopKeys, configScheme, daemonState,
                   consecutiveFailures, lastErrorClass, crashAlertSent>>

ResetAll ==
    /\ (configState = "Rejected" \/ daemonState = "Halted")
    /\ fbState \in {"Started", "Rejected"}
    /\ configState' = "Unloaded"
    /\ configTopKeys' = "ValidOnly"
    /\ configScheme' = "https"
    /\ daemonState' = "Stopped"
    /\ consecutiveFailures' = 0
    /\ lastErrorClass' = "None"
    /\ crashAlertSent' = FALSE
    /\ fbOutput' = "Logstash"
    /\ fbYamlScheme' = "https"
    /\ fbYamlProto' = "none"
    /\ fbEnvProto' = "https"
    /\ fbState' = "Stopped"
    /\ eventLog' = AppendEvent("ResetAll")

Next ==
    \/ \E tk \in TopKeys, sch \in Schemes : LoadConfig(tk, sch)
    \/ PollSuccess
    \/ PollTransientFailure
    \/ PollParameterBindingFailure
    \/ \E o \in FbOutputs, ys \in YamlHostSchemes, yp \in YamlProtos, ep \in Schemes :
          StartFilebeat(o, ys, yp, ep)
    \/ ResetAll

Fairness ==
    /\ WF_vars(LoadConfig("ValidOnly", "https"))
    /\ WF_vars(PollTransientFailure)
    /\ WF_vars(StartFilebeat("EsEnabled", "https", "none", "https"))
    /\ WF_vars(ResetAll)

Spec == Init /\ [][Next]_vars /\ Fairness

NoSilentUnknownConfigKey ==
    (configTopKeys = "UnknownKey") => (configState # "Valid" /\ daemonState # "Running")

NoPlaintextConfigStart ==
    (configScheme = "http") => (configState # "Valid" /\ daemonState # "Running")

ParamBindHaltsImmediately ==
    (lastErrorClass = "ParamBind") => (daemonState = "Halted" /\ crashAlertSent = TRUE)

ThresholdTriggersCrashAlert ==
    (consecutiveFailures = MaxFailures) => (daemonState = "Halted" /\ crashAlertSent = TRUE)

NoPlaintextElasticsearchStart ==
    (fbOutput = "EsEnabled" /\ fbState = "Started") =>
        (EsYamlIsHttps(fbYamlScheme, fbYamlProto) /\ fbEnvProto = "https")

SidecarAlwaysDecides ==
    (fbState = "Stopped") ~> (fbState \in {"Started", "Rejected"})
=============================================================================
