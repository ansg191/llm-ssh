import Foundation

/// Everything Tern sends to a language model: instructions, prompt templates, tool descriptions
/// and tool results. The text lives in Prompts.xcstrings, as Apple recommends for Foundation
/// Models prompts. Keys carry a version: to change a prompt for a new model, add a "-v2" entry
/// beside the old one instead of editing it, then point the case here at the new key.
///
/// Templates use %@ (or %1$@, %2$@ for several) for the values filled in. Keys starting with
/// "guide." describe the fields of tool arguments and structured outputs (@Guide).
nonisolated enum Prompt: String, CaseIterable {
    case assistantClosed = "assistant.closed-v1"
    case assistantInstructions = "assistant.instructions-v1"
    case assistantNotProdNote = "assistant.notProdNote-v1"
    case assistantProdNote = "assistant.prodNote-v1"
    case commandBarInstructions = "commandBar.instructions-v1"
    case commandBarRequest = "commandBar.request-v1"
    case commandBarTerminalContext = "commandBar.terminalContext-v1"
    case connectConnected = "connect.connected-v1"
    case connectFailed = "connect.failed-v1"
    case connectNeedsUser = "connect.needsUser-v1"
    case connectNone = "connect.none-v1"
    case connectUnknown = "connect.unknown-v1"
    case guideConnectHosts = "guide.connect.hosts-v1"
    case guideGeneratedCommandCommand = "guide.generatedCommand.command-v1"
    case guidePlanStepStatus = "guide.planStep.status-v1"
    case guidePlanStepTitle = "guide.planStep.title-v1"
    case guideReadTerminalLines = "guide.readTerminal.lines-v1"
    case guideRunCommandCommand = "guide.runCommand.command-v1"
    case guideRunCommandPurpose = "guide.runCommand.purpose-v1"
    case guideRunCommandTimeoutSeconds = "guide.runCommand.timeoutSeconds-v1"
    case guideRunTaskCommandHosts = "guide.runTaskCommand.hosts-v1"
    case guideSafetyVerdictReason = "guide.safetyVerdict.reason-v2"
    case guideSafetyVerdictVerdict = "guide.safetyVerdict.verdict-v2"
    case guideTaskSetupHosts = "guide.taskSetup.hosts-v1"
    case guideTaskSetupTitle = "guide.taskSetup.title-v1"
    case guideUpdatePlanSteps = "guide.updatePlan.steps-v1"
    case readTerminalNoTerminal = "readTerminal.noTerminal-v1"
    case readTerminalResult = "readTerminal.result-v1"
    case runCommandCouldNotRun = "runCommand.couldNotRun-v1"
    case runCommandExitStatus = "runCommand.exitStatus-v1"
    case runCommandFaceIDDeclined = "runCommand.faceIDDeclined-v1"
    case runCommandNoCommand = "runCommand.noCommand-v1"
    case runCommandNoExitStatus = "runCommand.noExitStatus-v1"
    case runCommandNoOutput = "runCommand.noOutput-v1"
    case runCommandNotConnected = "runCommand.notConnected-v1"
    case runCommandOutput = "runCommand.output-v1"
    case runCommandOutputOmitted = "runCommand.outputOmitted-v1"
    case runCommandProdBlocked = "runCommand.prodBlocked-v1"
    case runCommandRejected = "runCommand.rejected-v1"
    case runCommandRejectedAfterCheck = "runCommand.rejectedAfterCheck-v1"
    case runCommandResult = "runCommand.result-v1"
    case runCommandTimedOut = "runCommand.timedOut-v1"
    case runCommandTypedInTerminal = "runCommand.typedInTerminal-v1"
    case runTaskCommandConnectionLost = "runTaskCommand.connectionLost-v1"
    case runTaskCommandHostResult = "runTaskCommand.hostResult-v1"
    case runTaskCommandNoHosts = "runTaskCommand.noHosts-v1"
    case runTaskCommandNotConnected = "runTaskCommand.notConnected-v1"
    case runTaskCommandProdBlocked = "runTaskCommand.prodBlocked-v1"
    case runTaskCommandUnknownHosts = "runTaskCommand.unknownHosts-v1"
    case safetyCheckInstructions = "safetyCheck.instructions-v2"
    case safetyCheckNone = "safetyCheck.none-v1"
    case safetyCheckNotProdNote = "safetyCheck.notProdNote-v1"
    case safetyCheckProdNote = "safetyCheck.prodNote-v1"
    case safetyCheckRequest = "safetyCheck.request-v2"
    case tasksInstructions = "tasks.instructions-v1"
    case tasksRequest = "tasks.request-v1"
    case tasksSetupInstructions = "tasks.setup.instructions-v1"
    case tasksSetupRequest = "tasks.setup.request-v1"
    case toolConnectDescription = "tool.connect.description-v1"
    case toolReadTerminalDescription = "tool.readTerminal.description-v1"
    case toolRunCommandDescription = "tool.runCommand.description-v1"
    case toolRunTaskCommandDescription = "tool.runTaskCommand.description-v1"
    case toolUpdatePlanDescription = "tool.updatePlan.description-v1"
    case updatePlanResult = "updatePlan.result-v1"

    /// The prompt with its values filled in.
    func text(_ values: String...) -> String {
        let template = Bundle.main.localizedString(forKey: rawValue, value: nil, table: "Prompts")
        assert(template != rawValue, "Prompts.xcstrings has no entry for \(rawValue)")
        // The values are all strings, so the templates may only use %@.
        return values.isEmpty ? template : unsafe String(format: template, arguments: values)
    }
}
