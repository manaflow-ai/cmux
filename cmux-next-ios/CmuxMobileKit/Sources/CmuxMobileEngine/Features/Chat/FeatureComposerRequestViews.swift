#if os(iOS)
import SwiftUI

struct FeatureComposerApprovalPanel: View {
    @SwiftUI.Environment(\.featureThreadViewportHeight) private var viewportHeight
    let approval: FeatureApproval
    let position: Int
    let total: Int
    let isResponding: Bool
    let onDecision: (FeatureApprovalDecision) -> Void
    let onCancelTurn: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Pending approval")
                        .font(EngineTypography.eyebrow)
                        .tracking(1.3)
                        .textCase(.uppercase)
                        .foregroundStyle(EngineColors.warning)

                    Spacer()

                    if total > 1 {
                        Text("\(position)/\(total)")
                            .font(EngineTypography.supportingStrong.monospacedDigit())
                            .foregroundStyle(EngineColors.textTertiary)
                    }
                }

                Text(approval.appName ?? approval.title)
                    .font(EngineTypography.navigationTitle)
                    .foregroundStyle(EngineColors.textPrimary)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 5) {
                    Text(detailLabel)
                        .font(EngineTypography.supportingStrong)
                        .tracking(0.7)
                        .textCase(.uppercase)
                        .foregroundStyle(EngineColors.textTertiary)

                    // A patch or command can be a whole diff. Scroll it so
                    // the decision buttons below never leave the screen.
                    ScrollView {
                        Text(approval.detail)
                            .font(
                                approval.kind == .command
                                    ? EngineTypography.code
                                    : EngineTypography.threadBody
                            )
                            .foregroundStyle(EngineColors.textPrimary.opacity(0.92))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .cmuxEngineTextSize(approval.kind == .command)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: FeatureThreadViewport.panelHeight(220, in: viewportHeight))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(EngineColors.input, in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(EngineColors.border, lineWidth: 1)
                }
                .padding(.top, 9)

                if !approval.canRespond {
                    Text("The provider process for this request is no longer available. Interrupt or restart the run to continue.")
                        .font(EngineTypography.supporting)
                        .foregroundStyle(EngineColors.textSecondary)
                        .padding(.top, 9)
                }
                if let warning = options.compactMap(\.warning).first(where: { !$0.isEmpty }) {
                    Text(warning)
                        .font(EngineTypography.supporting)
                        .foregroundStyle(EngineColors.warning)
                        .padding(.top, 9)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .background(EngineColors.subtle)

            Divider().overlay(EngineColors.separator)

            VStack(spacing: 9) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                    ForEach(positiveOptions) { option in
                        approvalButton(
                            option.label,
                            background: option.decision == .allowOnce ? EngineColors.accent : .clear,
                            border: option.decision == .allowOnce ? .clear : EngineColors.border,
                            foreground: option.decision == .allowOnce ? .white : EngineColors.textPrimary,
                            action: { onDecision(option.decision) }
                        )
                    }
                }
                .disabled(!approval.canRespond)
                .opacity(approval.canRespond ? 1 : 0.56)

                HStack(spacing: 26) {
                    ForEach(negativeOptions) { option in
                        Button(option.label, role: .destructive) {
                            onDecision(option.decision)
                        }
                        .foregroundStyle(EngineColors.danger)
                        .frame(minHeight: EngineMetrics.minimumTapTarget)
                        .disabled(!approval.canRespond)
                        .opacity(approval.canRespond ? 1 : 0.56)
                    }

                    Button("Cancel turn", action: onCancelTurn)
                        .foregroundStyle(EngineColors.textTertiary)
                        .frame(minHeight: EngineMetrics.minimumTapTarget)
                }
                .font(EngineTypography.supportingStrong)
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 11)
        }
        .disabled(isResponding)
        .opacity(isResponding ? 0.56 : 1)
        .accessibilityElement(children: .contain)
    }

    private func approvalButton(
        _ title: String,
        background: Color,
        border: Color = .clear,
        foreground: Color = .white,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(EngineTypography.control.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: EngineMetrics.minimumTapTarget)
                .background(background, in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(border, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private var detailLabel: String {
        switch approval.kind {
        case .command: "Command"
        case .fileRead: "File access"
        case .fileChange: "File change"
        case .mcpElicitation: "App access"
        case .patch: "Patch"
        case .other: "Details"
        }
    }

    private var options: [FeatureApprovalOption] {
        approval.options ?? [
            FeatureApprovalOption(decision: .allowOnce, label: "Approve once"),
            FeatureApprovalOption(decision: .allowForSession, label: "Allow session"),
            FeatureApprovalOption(decision: .deny, label: "Decline"),
        ]
    }

    private var positiveOptions: [FeatureApprovalOption] {
        options.filter { $0.decision != .deny && $0.decision != .cancel }
    }

    private var negativeOptions: [FeatureApprovalOption] {
        options.filter { $0.decision == .deny || $0.decision == .cancel }
    }
}

struct FeatureComposerUserInputPanel: View {
    @SwiftUI.Environment(\.featureThreadViewportHeight) private var viewportHeight
    let input: FeatureUserInput
    let isResponding: Bool
    let onSubmit: ([String: FeatureInputAnswer], [String: [FeatureUploadAttachment]]) async -> Void
    var onDismiss: (() async -> Void)? = nil
    var environmentID: String? = nil
    var attachmentPreferences = FeatureEnvironmentPreferences()

    @State private var answers: [String: FeatureInputDraftAnswer] = [:]
    @State private var questionIndex = 0
    @State private var attachmentsByQuestionID: [String: [FeatureDraftAttachment]] = [:]
    @State private var preparation = FeatureAttachmentPreparationState()
    @State private var attachmentFlowActive = false
    @State private var restoredInputID: String?
    @State private var draftError: String?
    @State private var draftWrite: Task<Void, Never>?
    @State private var isSubmittingAnswer = false

    var body: some View {
        Group {
            if let question = activeQuestion {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Text(question.header)
                                .font(EngineTypography.eyebrow)
                                .tracking(1.3)
                                .textCase(.uppercase)
                                .foregroundStyle(EngineColors.accent)

                            Spacer()

                            if input.questions.count > 1 {
                                Text("\(questionIndex + 1)/\(input.questions.count)")
                                    .font(EngineTypography.supportingStrong.monospacedDigit())
                                    .foregroundStyle(EngineColors.textTertiary)
                            }
                        }

                        Text((try? AttributedString(
                            markdown: question.question,
                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                        )) ?? AttributedString(question.question))
                            .font(EngineTypography.navigationTitle)
                            .foregroundStyle(EngineColors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 5)

                        if question.allowsMultiple {
                            Text("Select one or more options")
                                .font(EngineTypography.supporting)
                                .foregroundStyle(EngineColors.textTertiary)
                                .padding(.top, 4)
                        }
                        if !input.canRespond {
                            Text("The provider process for this request is no longer available. Interrupt or restart the run to continue.")
                                .font(EngineTypography.supporting)
                                .foregroundStyle(EngineColors.textSecondary)
                                .padding(.top, 9)
                        }
                    }
                    .padding(.horizontal, 15)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EngineColors.subtle)

                    Divider().overlay(EngineColors.separator)

                    if !question.options.isEmpty {
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(
                                    Array(question.options.enumerated()),
                                    id: \.element.id
                                ) { index, option in
                                    optionButton(option, number: index + 1, question: question)
                                        .disabled(!input.canRespond || preparation.isPreparing || attachmentFlowActive)
                                        .opacity(input.canRespond ? 1 : 0.56)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                        }
                        .frame(maxHeight: FeatureThreadViewport.panelHeight(320, in: viewportHeight))
                        .scrollIndicators(.hidden)
                    }

                    if question.canWriteCustomAnswer {
                        HStack(spacing: 8) {
                            if input.supportsAttachments == true {
                                FeatureImageAttachmentPicker(
                                    attachments: attachmentBinding(questionID: question.id),
                                    preparationState: $preparation,
                                    isFlowActive: $attachmentFlowActive,
                                    draftOwnerID: "\(input.id):\(question.id)",
                                    environmentID: environmentID,
                                    imagesAllowed: attachmentPreferences.supportsImageUploads,
                                    maximumFileBytes: attachmentPreferences.maxFileAttachmentBytes,
                                    maximumCount: max(0, FeatureImageAttachmentLimits.maximumCount - otherAttachmentCount(questionID: question.id))
                                )
                                .disabled(restoredInputID != input.id)
                            }
                            Image(systemName: "pencil")
                                .font(EngineTypography.supporting)
                                .foregroundStyle(EngineColors.textTertiary)

                            TextField(
                                "Write custom answer",
                                text: answerBinding(for: question),
                                axis: .vertical
                            )
                            .font(EngineTypography.composer)
                            .lineLimit(1...4)
                            .submitLabel(.return)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: EngineMetrics.minimumTapTarget)
                        .background(
                            EngineColors.input,
                            in: RoundedRectangle(cornerRadius: 11)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11)
                                .stroke(EngineColors.inputBorder, lineWidth: 1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 7)
                        .disabled(!input.canRespond)
                    }

                    if !(attachmentsByQuestionID[question.id] ?? []).isEmpty {
                        FeatureAttachmentStrip(attachments: attachmentBinding(questionID: question.id))
                            .padding(.horizontal, 10)
                            .disabled(!input.canRespond)
                    }
                    if preparation.isPreparing || isResponding || isSubmittingAnswer {
                        Text(preparation.isPreparing ? preparation.statusLabel : responseStatus)
                            .font(EngineTypography.supporting)
                            .foregroundStyle(EngineColors.textSecondary)
                            .padding(.top, 6)
                    }
                    if let draftError {
                        Text(draftError)
                            .font(EngineTypography.supporting)
                            .foregroundStyle(EngineColors.danger)
                            .padding(.horizontal, 10)
                    }
                    if let attachmentBlocker {
                        Text(attachmentBlocker)
                            .font(EngineTypography.supporting)
                            .foregroundStyle(EngineColors.danger)
                            .padding(.horizontal, 10)
                    }

                    HStack(spacing: 8) {
                        if input.canDismiss, let onDismiss {
                            Button("Dismiss") {
                                let pendingWrite = draftWrite
                                isSubmittingAnswer = true
                                Task { @MainActor in
                                    defer { isSubmittingAnswer = false }
                                    await pendingWrite?.value
                                    await onDismiss()
                                }
                            }
                                .font(EngineTypography.control)
                                .foregroundStyle(EngineColors.textSecondary)
                                .frame(minHeight: EngineMetrics.minimumTapTarget)
                                .accessibilityLabel("Dismiss question without replying")
                                .disabled(!input.canRespond || preparation.isPreparing || attachmentFlowActive)
                        }
                        if questionIndex > 0 {
                            Button("Back") {
                                questionIndex -= 1
                            }
                            .disabled(preparation.isPreparing || attachmentFlowActive)
                            .font(EngineTypography.control.weight(.semibold))
                            .foregroundStyle(EngineColors.textSecondary)
                            .frame(
                                minWidth: EngineMetrics.minimumTapTarget,
                                minHeight: EngineMetrics.minimumTapTarget
                            )
                        }

                        Spacer()

                        Button(action: advanceOrSubmit) {
                            Text(isLastQuestion ? "Submit" : "Next question")
                                .font(EngineTypography.control.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: EngineMetrics.minimumTapTarget)
                                .background(EngineColors.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canAdvance)
                        .opacity(canAdvance ? 1 : 0.3)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 9)
                    .padding(.bottom, 11)
                }
                .disabled(isResponding || isSubmittingAnswer)
                .opacity(isResponding || isSubmittingAnswer ? 0.56 : 1)
            }
        }
        .onChange(of: input.id) {
            answers = [:]
            questionIndex = 0
            restoredInputID = nil
            attachmentsByQuestionID = [:]
            draftError = nil
        }
        .task(id: input.id) {
            let requestID = input.id
            do {
                let stored = try await FeatureComposerDraftStore.shared.draft(
                    for: FeatureQuestionAttachmentDraft.key(inputID: requestID)
                )
                try Task.checkCancellation()
                guard requestID == input.id else { return }
                attachmentsByQuestionID = try FeatureQuestionAttachmentDraft.decode(stored)
                    .filter { questionIDs.contains($0.key) }
                restoredInputID = requestID
            } catch is CancellationError {
                return
            } catch {
                restoredInputID = requestID
                draftError = "Could not restore question attachments."
            }
        }
        .onChange(of: attachmentsByQuestionID) { _, current in
            guard restoredInputID == input.id else { return }
            let key = FeatureQuestionAttachmentDraft.key(inputID: input.id)
            let previousWrite = draftWrite
            draftWrite = Task {
                await previousWrite?.value
                do {
                    try await FeatureComposerDraftStore.shared.setDraft(
                        FeatureQuestionAttachmentDraft.encode(current), for: key
                    )
                    draftError = nil
                } catch {
                    draftError = "Could not save question attachments. Keep this thread open to send them."
                }
            }
        }
        .onChange(of: questionIDs) { previousIDs, currentIDs in
            questionIndex = FeatureComposerQuestionReconciliation.index(
                current: questionIndex,
                previousQuestionIDs: previousIDs,
                currentQuestionIDs: currentIDs
            )
            answers = FeatureComposerQuestionReconciliation.answers(
                answers,
                currentQuestionIDs: currentIDs
            )
            attachmentsByQuestionID = attachmentsByQuestionID.filter { currentIDs.contains($0.key) }
        }
    }

    private var activeQuestion: FeatureInputQuestion? {
        guard input.questions.indices.contains(questionIndex) else { return nil }
        return input.questions[questionIndex]
    }

    private var questionIDs: [String] {
        input.questions.map(\.id)
    }

    private var isLastQuestion: Bool {
        questionIndex >= input.questions.count - 1
    }

    private var canAdvance: Bool {
        guard let activeQuestion, !isSubmittingAnswer, !preparation.isPreparing,
              !attachmentFlowActive else { return false }
        if !input.canRespond { return !isLastQuestion }
        guard restoredInputID == input.id, attachmentBlocker == nil else { return false }
        return normalizedAnswer(for: activeQuestion.id) != nil || hasAttachments(for: activeQuestion.id)
    }

    private var normalizedAnswers: [String: FeatureInputAnswer]? {
        var result: [String: FeatureInputAnswer] = [:]
        for question in input.questions {
            if let answer = normalizedAnswer(for: question.id) {
                result[question.id] = answer
            } else if !hasAttachments(for: question.id) {
                return nil
            }
        }
        return result
    }

    private func optionButton(
        _ option: FeatureInputOption,
        number: Int,
        question: FeatureInputQuestion
    ) -> some View {
        let isSelected = answers[question.id]?.isOptionSelected(option.wireValue, for: question) == true

        return Button {
            select(option.wireValue, for: question)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(EngineTypography.control)
                        .foregroundStyle(EngineColors.textPrimary)

                    if !option.detail.isEmpty, option.detail != option.label {
                        Text(option.detail)
                            .font(EngineTypography.supporting)
                            .foregroundStyle(EngineColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(EngineTypography.supporting.weight(.bold))
                        .foregroundStyle(EngineColors.accent)
                } else if number <= 9 {
                    Text("\(number)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(EngineColors.textTertiary)
                        .frame(width: 20, height: 20)
                        .overlay {
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(EngineColors.border, lineWidth: 1)
                        }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: EngineMetrics.minimumTapTarget, alignment: .leading)
            .background(
                isSelected ? EngineColors.accent.opacity(0.12) : EngineColors.subtle,
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        isSelected ? EngineColors.accent.opacity(0.46) : Color.clear,
                        lineWidth: 1
                    )
            }
        }
        .buttonStyle(.plain)
    }

    private func answerBinding(for question: FeatureInputQuestion) -> Binding<String> {
        Binding(
            get: { (answers[question.id] ?? FeatureInputDraftAnswer(question: question)).customAnswer },
            set: {
                guard input.canRespond else { return }
                answers[question.id, default: FeatureInputDraftAnswer(question: question)].setCustomAnswer($0, for: question)
            }
        )
    }

    private func select(_ value: String, for question: FeatureInputQuestion) {
        guard input.canRespond else { return }
        answers[question.id, default: FeatureInputDraftAnswer(question: question)].toggleOption(value, for: question)
        if question.allowsMultiple {
            return
        }
        guard !isLastQuestion else { return }
        let selectedQuestionID = question.id
        Task { @MainActor in
            await Task.yield()
            guard activeQuestion?.id == selectedQuestionID,
                  !isLastQuestion else {
                return
            }
            questionIndex += 1
        }
    }

    private func advanceOrSubmit() {
        guard canAdvance else { return }
        if !isLastQuestion {
            questionIndex += 1
        } else if let normalizedAnswers {
            let submitted = attachmentsByQuestionID.filter { hasAttachments(for: $0.key) }
                .mapValues { $0.map(FeatureUploadAttachment.init) }
            let pendingWrite = draftWrite
            isSubmittingAnswer = true
            Task { @MainActor in
                defer { isSubmittingAnswer = false }
                await pendingWrite?.value
                await onSubmit(normalizedAnswers, submitted)
            }
        } else if let unanswered = input.questions.firstIndex(where: {
            normalizedAnswer(for: $0.id) == nil && !hasAttachments(for: $0.id)
        }) {
            questionIndex = unanswered
        }
    }

    private func hasAttachments(for questionID: String) -> Bool {
        input.supportsAttachments == true
            && input.questions.contains { $0.id == questionID && $0.canWriteCustomAnswer }
            && !(attachmentsByQuestionID[questionID] ?? []).isEmpty
    }

    private var responseStatus: String {
        attachmentsByQuestionID.values.contains { !$0.isEmpty }
            ? "Uploading attachments and sending answer..."
            : "Sending answer..."
    }

    private var attachmentBlocker: String? {
        if attachmentsByQuestionID.contains(where: { !$0.value.isEmpty && !hasAttachments(for: $0.key) }) {
            return "Attachments are no longer supported for this question. Remove them to send the answer."
        }
        return nil
    }

    private func otherAttachmentCount(questionID: String) -> Int {
        attachmentsByQuestionID.reduce(0) { count, entry in
            count + (entry.key == questionID ? 0 : entry.value.count)
        }
    }

    private func attachmentBinding(questionID: String) -> Binding<[FeatureDraftAttachment]> {
        let requestID = input.id
        return Binding(
            get: { attachmentsByQuestionID[questionID] ?? [] },
            set: { next in
                guard requestID == input.id else { return }
                attachmentsByQuestionID[questionID] = next
            }
        )
    }

    private func normalizedAnswer(for questionID: String) -> FeatureInputAnswer? {
        guard let question = input.questions.first(where: { $0.id == questionID }) else { return nil }
        return (answers[questionID] ?? FeatureInputDraftAnswer(question: question)).normalized(for: question)
    }
}

enum FeatureComposerQuestionReconciliation {
    static func index(
        current: Int,
        previousQuestionIDs: [String],
        currentQuestionIDs: [String]
    ) -> Int {
        guard !currentQuestionIDs.isEmpty else { return 0 }
        if previousQuestionIDs.indices.contains(current),
           let retained = currentQuestionIDs.firstIndex(
               of: previousQuestionIDs[current]
           ) {
            return retained
        }
        return min(max(0, current), currentQuestionIDs.count - 1)
    }

    static func answers(
        _ answers: [String: FeatureInputDraftAnswer],
        currentQuestionIDs: [String]
    ) -> [String: FeatureInputDraftAnswer] {
        let liveIDs = Set(currentQuestionIDs)
        return answers.filter { liveIDs.contains($0.key) }
    }
}

#endif
