import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class SpellCheckerViewModel: ObservableObject {
    static let shared = SpellCheckerViewModel()

    @Published var workspaceMode: WorkspaceMode {
        didSet {
            if SettingsManager.shared.workspaceMode != workspaceMode {
                SettingsManager.shared.workspaceMode = workspaceMode
            }
            errorMessage = nil
        }
    }

    @Published var freeTextBuffer: EditorBuffer = EditorBuffer()

    @Published var mailBuffer: EditorBuffer = EditorBuffer(
        text: """
        Bonjour,

        Je vous envoyerai les document concernant le projet demain matin. J'ai vérifié tout les détails et tout semble fonctioner correctement.

        Merci beaucoups pour votre aide!
        """,
        result: SpellCheckResult(
            detectedLanguage: "French",
            languageFlag: "🇫🇷",
            issues: [
                SpellIssue(
                    original: "envoyerai",
                    suggestion: "enverrai",
                    type: .spelling,
                    explanation: "Conjugaison irrégulière du verbe envoyer au futur simple : « j'enverrai »."
                ),
                SpellIssue(
                    original: "les document",
                    suggestion: "les documents",
                    type: .grammar,
                    explanation: "Accord au pluriel du nom « document » après l'article « les »."
                ),
                SpellIssue(
                    original: "tout les détails",
                    suggestion: "tous les détails",
                    type: .grammar,
                    explanation: "Devant un nom masculin pluriel, « tous » s'écrit avec un « s »."
                ),
                SpellIssue(
                    original: "fonctioner",
                    suggestion: "fonctionner",
                    type: .spelling,
                    explanation: "Le verbe « fonctionner » prend deux « n »."
                ),
                SpellIssue(
                    original: "Merci beaucoups",
                    suggestion: "Merci beaucoup",
                    type: .spelling,
                    explanation: "L'adverbe « beaucoup » est invariable et ne prend jamais de « s »."
                )
            ]
        )
    )

    @Published var emailRecipient: String = ""
    @Published var emailSubject: String = ""

    @Published var isCheckingFreeText: Bool = false
    @Published var isCheckingMail: Bool = false
    @Published var errorMessage: String? = nil
    @Published var statusBanner: String? = nil
    @Published var justCopied: Bool = false

    @Published var displayMode: EditorDisplayMode = .fineGrained

    private var debounceTasks: [WorkspaceMode: Task<Void, Never>] = [:]
    private var activeCheckTasks: [WorkspaceMode: Task<Void, Never>] = [:]
    private var checkGenerations: [WorkspaceMode: Int] = [.freeText: 0, .appleMail: 0]
    private var copyFeedbackTask: Task<Void, Never>?

    private init() {
        self.workspaceMode = SettingsManager.shared.workspaceMode
        self.mailBuffer.selectedIssueID = self.mailBuffer.result.issues.first?.id
    }

    // MARK: - Active Buffer Accessors

    var text: String {
        get { buffer(for: workspaceMode).text }
        set { updateBuffer(for: workspaceMode) { $0.text = newValue } }
    }

    var result: SpellCheckResult {
        get { buffer(for: workspaceMode).result }
        set { updateBuffer(for: workspaceMode) { $0.result = newValue } }
    }

    var selectedIssueID: UUID? {
        get { buffer(for: workspaceMode).selectedIssueID }
        set { updateBuffer(for: workspaceMode) { $0.selectedIssueID = newValue } }
    }

    var selectedCategoryFilter: IssueCategory? {
        get { buffer(for: workspaceMode).selectedCategoryFilter }
        set { updateBuffer(for: workspaceMode) { $0.selectedCategoryFilter = newValue } }
    }

    var isChecking: Bool {
        workspaceMode == .freeText ? isCheckingFreeText : isCheckingMail
    }

    var filteredIssues: [SpellIssue] {
        let current = buffer(for: workspaceMode)
        guard let filter = current.selectedCategoryFilter else {
            return current.result.issues
        }
        return current.result.issues.filter { $0.type == filter }
    }

    var wordCount: Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    private func buffer(for mode: WorkspaceMode) -> EditorBuffer {
        mode == .freeText ? freeTextBuffer : mailBuffer
    }

    private func updateBuffer(for mode: WorkspaceMode, _ mutate: (inout EditorBuffer) -> Void) {
        if mode == .freeText {
            mutate(&freeTextBuffer)
        } else {
            mutate(&mailBuffer)
        }
    }

    private func setChecking(_ checking: Bool, for mode: WorkspaceMode) {
        if mode == .freeText {
            isCheckingFreeText = checking
        } else {
            isCheckingMail = checking
        }
    }

    // MARK: - Spell Checking

    func scheduleDebouncedCheck(for mode: WorkspaceMode? = nil, delayNanoseconds: UInt64 = 1_800_000_000) {
        let targetMode = mode ?? workspaceMode
        debounceTasks[targetMode]?.cancel()
        debounceTasks[targetMode] = Task {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            await runSpellCheck(for: targetMode)
        }
    }

    func runSpellCheck(for mode: WorkspaceMode? = nil) async {
        let targetMode = mode ?? workspaceMode
        debounceTasks[targetMode]?.cancel()
        activeCheckTasks[targetMode]?.cancel()

        let currentText = buffer(for: targetMode).text
        guard !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            updateBuffer(for: targetMode) {
                $0.result = .empty
                $0.selectedIssueID = nil
            }
            if targetMode == workspaceMode {
                errorMessage = nil
            }
            setChecking(false, for: targetMode)
            return
        }

        let nextGeneration = (checkGenerations[targetMode] ?? 0) + 1
        checkGenerations[targetMode] = nextGeneration

        let settings = SettingsManager.shared
        let provider = settings.selectedProvider
        let model = settings.selectedModel
        let apiKey = settings.apiKey(for: provider)
        let endpoint = settings.ollamaEndpoint

        setChecking(true, for: targetMode)
        if targetMode == workspaceMode {
            errorMessage = nil
        }

        let task = Task { @MainActor in
            do {
                let checkResult = try await LLMService.shared.checkText(
                    currentText,
                    provider: provider,
                    model: model,
                    apiKey: apiKey,
                    ollamaEndpoint: endpoint,
                    workspaceMode: targetMode
                )
                guard !Task.isCancelled, nextGeneration == self.checkGenerations[targetMode] else { return }
                self.updateBuffer(for: targetMode) {
                    $0.result = checkResult
                    $0.selectedIssueID = checkResult.issues.first?.id
                }
                self.setChecking(false, for: targetMode)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                guard nextGeneration == self.checkGenerations[targetMode] else { return }
                if targetMode == self.workspaceMode {
                    self.errorMessage = error.localizedDescription
                }
                self.setChecking(false, for: targetMode)
            }
        }
        activeCheckTasks[targetMode] = task
        await task.value
    }

    // MARK: - Fine-Grained Actions

    func acceptIssue(_ issue: SpellIssue, in mode: WorkspaceMode? = nil, syncToMail: Bool = false) {
        let targetMode = mode ?? workspaceMode
        let locatedRect = targetMode == .appleMail
            ? MailInlineOverlayController.shared.snapshot?.locatedIssues
                .first(where: { $0.issue.id == issue.id })?.primaryRect
            : nil

        updateBuffer(for: targetMode) { buf in
            if let range = MailHTMLPreserver.findBestMatchRange(of: issue.original, in: buf.text) {
                buf.text.replaceSubrange(range, with: issue.suggestion)
            }
            buf.result.issues.removeAll { $0.id == issue.id }
            if buf.selectedIssueID == issue.id {
                buf.selectedIssueID = buf.result.issues.first?.id
            }
        }

        if targetMode == workspaceMode {
            showTransientBanner(SettingsManager.shared.l10n.appliedSingleFix(original: issue.original, suggestion: issue.suggestion))
        }

        if syncToMail && targetMode == .appleMail {
            pushReplacementsToMail([(original: issue.original, suggestion: issue.suggestion, targetCocoaRect: locatedRect)])
        }
    }

    func dismissIssue(_ issue: SpellIssue, in mode: WorkspaceMode? = nil) {
        let targetMode = mode ?? workspaceMode
        updateBuffer(for: targetMode) { buf in
            buf.result.issues.removeAll { $0.id == issue.id }
            if buf.selectedIssueID == issue.id {
                buf.selectedIssueID = buf.result.issues.first?.id
            }
        }
    }

    func updateIssueSuggestion(_ issue: SpellIssue, newSuggestion: String, in mode: WorkspaceMode? = nil) {
        let targetMode = mode ?? workspaceMode
        updateBuffer(for: targetMode) { buf in
            if let idx = buf.result.issues.firstIndex(where: { $0.id == issue.id }) {
                buf.result.issues[idx].suggestion = newSuggestion
            }
        }
    }

    @discardableResult
    func acceptAll(category: IssueCategory? = nil, in mode: WorkspaceMode? = nil, syncToMail: Bool = false) -> Int {
        let targetMode = mode ?? workspaceMode
        let currentBuf = buffer(for: targetMode)
        let issuesToApply = category == nil
            ? currentBuf.result.issues
            : currentBuf.result.issues.filter { $0.type == category }

        let currentLocated = targetMode == .appleMail
            ? (MailInlineOverlayController.shared.snapshot?.locatedIssues ?? [])
            : []
        var count = 0
        var appliedPairs: [(original: String, suggestion: String, targetCocoaRect: CGRect?)] = []

        updateBuffer(for: targetMode) { buf in
            for issue in issuesToApply {
                let rect = currentLocated.first(where: { $0.issue.id == issue.id })?.primaryRect
                if let range = MailHTMLPreserver.findBestMatchRange(of: issue.original, in: buf.text) {
                    buf.text.replaceSubrange(range, with: issue.suggestion)
                    appliedPairs.append((original: issue.original, suggestion: issue.suggestion, targetCocoaRect: rect))
                    count += 1
                } else {
                    appliedPairs.append((original: issue.original, suggestion: issue.suggestion, targetCocoaRect: rect))
                    count += 1
                }
            }

            if let category {
                buf.result.issues.removeAll { $0.type == category }
            } else {
                buf.result.issues.removeAll()
            }
            buf.selectedIssueID = buf.result.issues.first?.id
        }

        if targetMode == workspaceMode {
            showTransientBanner(SettingsManager.shared.l10n.appliedMultipleFixes(count))
        }

        if syncToMail && targetMode == .appleMail && !appliedPairs.isEmpty {
            pushReplacementsToMail(appliedPairs)
        }
        return count
    }

    // MARK: - Free Text (Standalone Clipboard) Actions

    func pasteFromClipboardAndCheck() async {
        workspaceMode = .freeText
        errorMessage = nil

        guard let clip = NSPasteboard.general.string(forType: .string),
              !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showTransientBanner(SettingsManager.shared.l10n.clipboardEmptyToast)
            return
        }

        freeTextBuffer.text = clip
        freeTextBuffer.result = .empty
        freeTextBuffer.selectedIssueID = nil
        freeTextBuffer.selectedCategoryFilter = nil
        showTransientBanner(SettingsManager.shared.l10n.pastedFromClipboardToast(clip.count))
        await runSpellCheck(for: .freeText)
    }

    func openNewFreeText() {
        workspaceMode = .freeText
        clearFreeText()
    }

    func clearFreeText() {
        debounceTasks[.freeText]?.cancel()
        activeCheckTasks[.freeText]?.cancel()
        checkGenerations[.freeText] = (checkGenerations[.freeText] ?? 0) + 1
        isCheckingFreeText = false
        freeTextBuffer = EditorBuffer()
        if workspaceMode == .freeText {
            errorMessage = nil
        }
    }

    func copyCorrectedTextToClipboard(hideIfConfigured: Bool = true) {
        let currentText = buffer(for: workspaceMode).text
        guard !currentText.isEmpty else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentText, forType: .string)

        triggerCopiedFeedback()
        showTransientBanner(SettingsManager.shared.l10n.copiedToClipboardToast)

        if hideIfConfigured && SettingsManager.shared.hideAfterCopy {
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                NSApp.hide(nil)
            }
        }
    }

    func acceptAllAndCopy(category: IssueCategory? = nil, hideIfConfigured: Bool = true) {
        let appliedCount = acceptAll(category: category, in: .freeText, syncToMail: false)
        let currentText = freeTextBuffer.text
        guard !currentText.isEmpty else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentText, forType: .string)

        triggerCopiedFeedback()
        if appliedCount > 0 {
            showTransientBanner(SettingsManager.shared.l10n.acceptedAllAndCopiedToast(appliedCount))
        } else {
            showTransientBanner(SettingsManager.shared.l10n.copiedToClipboardToast)
        }

        if hideIfConfigured && SettingsManager.shared.hideAfterCopy {
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                NSApp.hide(nil)
            }
        }
    }

    func loadExternalFreeTextAndCheck(_ externalText: String) async {
        workspaceMode = .freeText
        errorMessage = nil
        freeTextBuffer.text = externalText
        freeTextBuffer.result = .empty
        freeTextBuffer.selectedIssueID = nil
        freeTextBuffer.selectedCategoryFilter = nil
        await runSpellCheck(for: .freeText)
    }

    private func triggerCopiedFeedback() {
        justCopied = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self.justCopied = false
        }
    }

    // MARK: - Apple Mail Actions

    /// Updates ONLY the Apple Mail buffer from background Mail monitoring so Free Text is never overwritten.
    func handleIncomingMailText(_ newMailText: String) {
        guard SettingsManager.shared.autoCheckInMail, !isCheckingMail else { return }
        mailBuffer.text = newMailText
        scheduleDebouncedCheck(for: .appleMail, delayNanoseconds: 2_200_000_000)
    }

    func pullFromMailAndCheck(activatePlumeAfterPull: Bool = true) async {
        if activatePlumeAfterPull {
            workspaceMode = .appleMail
        }
        errorMessage = nil
        let pullResult = await MailIntegrationService.shared.pullTextFromMail(activatePlumeAfterPull: activatePlumeAfterPull)
        switch pullResult {
        case .success(let mailText):
            mailBuffer.text = mailText
            if workspaceMode == .appleMail {
                showTransientBanner(SettingsManager.shared.l10n.pulledFromMailToast(mailText.count))
            }
            await runSpellCheck(for: .appleMail)
        case .failure(let err):
            if workspaceMode == .appleMail || activatePlumeAfterPull {
                errorMessage = err.localizedDescription
            }
        }
    }

    func pushReplacementsToMail(_ replacements: [(original: String, suggestion: String, targetCocoaRect: CGRect?)]) {
        errorMessage = nil
        let currentText = mailBuffer.text
        Task {
            let applyResult = await MailIntegrationService.shared.applyIssueReplacementsToMail(
                replacements,
                fallbackText: currentText
            )
            switch applyResult {
            case .success:
                if self.workspaceMode == .appleMail {
                    showTransientBanner(SettingsManager.shared.l10n.replacedInMailToast)
                }
            case .failure(let err):
                errorMessage = SettingsManager.shared.l10n.copiedToClipboardFallback(err.localizedDescription)
            }
        }
    }

    func pushToMail() {
        errorMessage = nil
        let currentText = mailBuffer.text
        Task {
            let applyResult = await MailIntegrationService.shared.applyCorrectedTextToMail(currentText)
            switch applyResult {
            case .success:
                showTransientBanner(SettingsManager.shared.l10n.replacedInMailToast)
            case .failure(let err):
                errorMessage = SettingsManager.shared.l10n.copiedToClipboardFallback(err.localizedDescription)
            }
        }
    }

    func openOrSendInMail(sendImmediately: Bool) {
        MailIntegrationService.shared.openDraftInAppleMail(
            recipient: emailRecipient,
            subject: emailSubject,
            body: mailBuffer.text,
            sendImmediately: sendImmediately
        )
        showTransientBanner(sendImmediately
            ? "Sent/Opened email to \(emailRecipient) in Apple Mail"
            : "Opened compose window to \(emailRecipient) in Apple Mail")
    }

    private func showTransientBanner(_ message: String) {
        statusBanner = message
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.statusBanner == message {
                self.statusBanner = nil
            }
        }
    }
}
