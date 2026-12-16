import Foundation
import RecordToTextCore

@MainActor
final class OpenAIBatchController: ObservableObject {
    @Published private(set) var batchPreview: [OpenAIPreview] = []
    @Published private(set) var confirmingAudio = false {
        didSet { host?.refreshQueueSleep() }
    }
    @Published private(set) var astraTrial: AstraTrial?
    @Published private(set) var trialState: AstraTrialState = .ready
    @Published var reviewID: UUID? {
        didSet { host?.refreshQueueSleep() }
    }

    var openAITransport: any OpenAITransport = OfficialTransport()
    weak var host: AppViewModel?

    private let paths: ApplicationPaths
    private var previewTask: Task<Void, Never>?
    private var previewID: UUID?
    private var grants = [UUID: OpenAIExecution]()
    private var previewOptions: OpenAIOptions?
    private var previewKey: UUID?

    init(paths: ApplicationPaths) {
        self.paths = paths
    }

    deinit {
        previewTask?.cancel()
    }

    func clearGrants() {
        grants.removeAll()
    }

    func clearGrant(for id: UUID) {
        grants[id] = nil
    }

    func consumeGrant(for id: UUID) -> OpenAIExecution? {
        grants.removeValue(forKey: id)
    }

    func cancelAudioBatch() {
        host?.queueScheduler.clearRunScopeAndAuthorizedContinuations()
        previewID = nil
        previewKey = nil
        previewTask?.cancel()
        previewTask = nil
        astraTrial = nil
        trialState = .ready
        batchPreview = []
        confirmingAudio = false
        grants.removeAll()
        host?.queueScheduler.manualDrainRequested = false
    }

    private func preparePreview(_ job: TranscriptionJob, ffprobe: URL) async throws -> OpenAIPreview {
        let paths = paths
        let worker = Task.detached { try await OpenAIPreview.prepare(job, paths: paths, ffprobe: ffprobe) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func previewAudioBatch() {
        guard let host, !confirmingAudio, !host.isTerminating,
              let first = host.queueScheduler.nextRunnableJobID
        else { return }
        guard host.credentialProbe.openAIKey != nil && !host.credentialProbe.keyBusy else {
            host.alert = UserFacingAlert(
                title: "等待 OpenAI 金鑰",
                message: "請到設定確認金鑰後再開始，所有錄音仍在佇列。"
            )
            return
        }
        let selected = host.jobs.filter {
            host.queueScheduler.isRunnable($0) && $0.snapshot.backendType == .openAI
        }
        guard selected.first?.id == first else { return }
        let token = UUID()
        let options = host.settings.openAI
        previewID = token
        previewOptions = options
        previewKey = host.credentialProbe.openAIKeyGeneration
        confirmingAudio = true
        previewTask = Task { [weak self] in
            guard let self, let host = self.host else { return }
            do {
                var rows = [OpenAIPreview]()
                for job in selected {
                    guard job.snapshot.openAI.mode == .standard || options.enableDeep else {
                        throw OpenAIPreview.Disabled()
                    }
                    let ffprobe = try host.localModel.resolveAudioTool(
                        .ffprobe,
                        settings: host.localModel.runtimeSettings(for: job.snapshot)
                    )
                    let row = try await self.preparePreview(job, ffprobe: ffprobe)
                    try Task.checkCancellation()
                    rows.append(row)
                }
                guard self.previewID == token, !host.isTerminating else { return }
                self.batchPreview = rows
            } catch {
                guard self.previewID == token else { return }
                self.cancelAudioBatch()
                host.alert = UserFacingAlert(title: "尚未傳送錄音", message: error.localizedDescription)
            }
        }
    }

    private var confirmedPreviewKey: String? {
        guard let host, confirmingAudio, !host.isTerminating, reviewID == nil,
              !host.recoveryCleanup.isUnsuccessfulCleanupRunning,
              !host.credentialProbe.keyBusy,
              previewKey == host.credentialProbe.openAIKeyGeneration,
              previewOptions == host.settings.openAI
        else { return nil }
        return host.credentialProbe.openAIKey
    }

    func currentAstraVocabulary() throws -> PromptBuildResult {
        guard let host else { throw OpenAIError.authorization }
        return try host.buildPrompt()
    }

    /// Re-probe the same source before replacing exactly one unsubmitted
    /// snapshot. A canceled sheet, another edit or a changed key wins the race.
    func reviseAstra(
        _ row: OpenAIPreview,
        profile: AstraProfile,
        terms: [String],
        references: AstraReferences?,
        useCurrentSources: Bool = false
    ) async throws {
        guard let host, let token = previewID, confirmedPreviewKey != nil, astraTrial == nil,
              !host.queueScheduler.hasActiveJob, host.settings.openAI.enableDeep,
              row.scope.snapshot.openAI.mode == .deep,
              let job = host.jobs.first(where: { host.queueScheduler.isRunnable($0) && row.scope.matches($0) }),
              batchPreview.contains(where: { $0.scope == row.scope })
        else { throw OpenAIError.authorization }

        var revised = job
        if job.canUpdateQueuedEngine(activeJobID: host.queueScheduler.activeJobID) {
            let current = useCurrentSources ? try host.buildPrompt() : nil
            guard current == nil || current?.terms == terms else { throw OpenAIError.authorization }
            revised.snapshot = try job.snapshot.revisingAstra(
                profile: profile,
                terms: terms,
                references: references,
                sources: current?.sources
            )
            revised.keepQueuedEngine = true
        } else {
            var shorter = job.snapshot.openAI.profile
            guard row.scope.resume != nil, shorter.segmentSeconds > 300 else { throw OpenAIError.authorization }
            shorter.segmentSeconds = 300
            guard profile == shorter, terms == job.snapshot.terms, references == job.snapshot.openAI.references
            else { throw OpenAIError.authorization }
            revised.snapshot.openAI.profile = shorter
        }

        let ffprobe = try host.localModel.resolveAudioTool(
            .ffprobe,
            settings: host.localModel.runtimeSettings(for: revised.snapshot)
        )
        let fresh = try await preparePreview(revised, ffprobe: ffprobe)
        try Task.checkCancellation()
        guard token == previewID, confirmedPreviewKey != nil, astraTrial == nil,
              !host.queueScheduler.hasActiveJob,
              fresh.scope.identity == row.scope.identity,
              fresh.scope.range == row.scope.range,
              let i = host.jobs.firstIndex(where: { $0 == job && host.queueScheduler.isRunnable($0) }),
              let p = batchPreview.firstIndex(where: { $0.scope == row.scope })
        else { throw OpenAIError.authorization }

        grants[job.id] = nil
        previewID = UUID()
        host.queueScheduler.runScope[job.id] = revised
        host.mutateJobs { $0[i] = revised }
        batchPreview[p] = fresh
        host.persistJobs()
    }

    func previewAstraTrial(_ id: UUID) {
        guard let host, astraTrial == nil, confirmingAudio,
              let row = batchPreview.first(where: { $0.id == id }),
              row.canTrial
        else { return }
        do {
            astraTrial = try AstraTrial(scope: row.scope, pending: row.pending)
            trialState = .ready
        } catch {
            cancelAudioBatch()
            host.alert = UserFacingAlert(title: "無法準備試轉", message: error.localizedDescription)
        }
    }

    func selectTrialStart(_ startMS: Int) {
        guard case .ready = trialState else { return }
        try? astraTrial?.select(startMS: startMS)
    }

    func returnToBatchPreview() {
        guard !trialState.isRunning else { return }
        astraTrial = nil
        trialState = .ready
    }

    func cancelAstraTrial() {
        guard trialState.isRunning else { return }
        previewTask?.cancel()
        trialState = .stopped("已取消試轉。若 OpenAI 已收到請求，仍可能計費。")
    }

    private func validTrialJob(_ trial: AstraTrial) -> TranscriptionJob? {
        guard let host, host.settings.openAI.enableDeep, confirmedPreviewKey != nil,
              !host.queueScheduler.hasActiveJob,
              let job = host.jobs.first(where: { $0.id == trial.scope.id }),
              host.queueScheduler.isRunnable(job),
              trial.scope.matches(job)
        else { return nil }
        return job
    }

    func confirmAstraTrial() {
        guard let host, case .ready = trialState, let trial = astraTrial, let token = previewID else { return }
        guard let key = confirmedPreviewKey, let job = validTrialJob(trial) else {
            trialState = .stopped("工作、設定或金鑰已變更。請關閉後重新開始，核對傳送內容。")
            return
        }
        let client = OpenAIClient(
            key: key,
            transport: openAITransport,
            allowance: .init(host.settings.openAI.budgetUSD)
        )
        trialState = .running
        previewTask = Task { [weak self] in
            guard let self, let host = self.host else { return }
            do {
                let local = host.localModel.runtimeSettings(for: trial.scope.snapshot)
                let ffprobe = try host.localModel.resolveAudioTool(.ffprobe, settings: local)
                if trial.scope.resume != nil {
                    let fresh = try await self.preparePreview(job, ffprobe: ffprobe)
                    guard fresh.scope == trial.scope, fresh.pending.contains(where: {
                        $0.start <= trial.clip.start && trial.clip.end <= $0.end
                    }) else { throw OpenAIError.authorization }
                }
                let ffmpeg = try host.localModel.resolveAudioTool(.ffmpeg, settings: local)
                let report = try await trial.run(paths: self.paths, ffmpeg: ffmpeg, ffprobe: ffprobe, client: client) {
                    guard self.previewID == token, self.trialState.isRunning, self.validTrialJob(trial) != nil
                    else { throw OpenAIError.authorization }
                }
                guard !Task.isCancelled, self.previewID == token else { return }
                guard self.validTrialJob(trial) != nil else {
                    self.trialState = .stopped("工作或設定已變更。這次試轉可能已計費，請重新核對。")
                    return
                }
                self.trialState = .finished(report)
            } catch {
                guard !Task.isCancelled, self.previewID == token else { return }
                self.trialState = .stopped("尚未送出試轉。" + error.localizedDescription)
            }
        }
    }

    func confirmAudioBatch() {
        guard let host, confirmingAudio, astraTrial == nil, !batchPreview.isEmpty else { return }
        let rows = batchPreview.filter { row in
            host.jobs.contains { host.queueScheduler.isRunnable($0) && row.scope.matches($0) }
        }
        guard !rows.isEmpty, let key = confirmedPreviewKey,
              host.queueScheduler.nextRunnableJobID == rows.first?.id
        else {
            cancelAudioBatch()
            host.alert = UserFacingAlert(title: "工作或設定已變更", message: "請重新開始，核對本次傳送內容。")
            return
        }
        let approved = host.queueScheduler.runScope.filter { id, job in
            job.snapshot.backendType != .openAI || rows.contains { $0.id == id }
        }
        let continuations = host.queueScheduler.authorizedContinuations
        cancelAudioBatch()
        host.queueScheduler.runScope = approved
        host.queueScheduler.authorizedContinuations = continuations
        let generation = host.credentialProbe.openAIKeyGeneration
        let cap = host.settings.openAI.budgetUSD
        let allowance = OpenAIAllowance(cap)
        for row in rows {
            let client = OpenAIClient(
                key: key,
                transport: openAITransport,
                allowance: allowance,
                authorizePost: { @MainActor [weak host] in
                    guard let host, !host.isTerminating, !host.credentialProbe.keyBusy,
                          host.credentialProbe.openAIKeyGeneration == generation,
                          host.settings.openAI.budgetUSD == cap,
                          host.queueScheduler.activeJobID == row.id,
                          !host.queueScheduler.cancellationRequested.contains(row.id),
                          host.jobs.contains(where: row.scope.matches),
                          row.scope.snapshot.openAI.mode == .standard || host.settings.openAI.enableDeep
                    else { throw OpenAIError.authorization }
                }
            )
            grants[row.id] = OpenAIExecution(scope: row.scope, client: client, pending: row.pending)
        }
        host.queueScheduler.manualDrainRequested = true
        host.queueScheduler.scheduleQueueIfNeeded()
    }

    var canReview: Bool {
        guard let host else { return false }
        return !confirmingAudio && reviewID == nil && !host.queueScheduler.hasActiveJob
            && host.queueScheduler.queueTask == nil && !host.recoveryCleanup.isUnsuccessfulCleanupRunning
            && !host.isTerminating && !host.jobPersistenceLoadBlocked && !host.credentialProbe.keyBusy
    }

    func review(
        _ session: ReaderSession,
        id: UUID,
        keywords: [String],
        background: String
    ) async throws -> AstraReview {
        guard let host, canReview, session === host.reader, session.reviewing, !session.isReading,
              let source = session.audio, let identity = session.recording,
              let clip = session.interval, let key = host.credentialProbe.openAIKey
        else { throw OpenAIError.authorization }
        reviewID = id
        defer { if reviewID == id { reviewID = nil } }
        let revision = session.revision
        let doc = session.doc
        let selection = session.selection
        let text = session.text
        let options = host.settings.openAI
        func check() throws {
            try Task.checkCancellation()
            guard reviewID == id, session === host.reader, session.reviewing, revision == session.revision,
                  session.interval == clip, session.selection == selection, session.recording == identity,
                  options == host.settings.openAI, host.credentialProbe.openAIKey == key, !host.isTerminating
            else { throw OpenAIError.authorization }
        }
        var local = host.settings
        local.backendType = .openAI
        let data = try await OpenAIAudio.prepareReview(
            source: source,
            identity: identity,
            clip: clip,
            ffmpeg: host.localModel.resolveAudioTool(.ffmpeg, settings: local),
            ffprobe: host.localModel.resolveAudioTool(.ffprobe, settings: local),
            paths: paths,
            verifiedAttributeSignature: session.verifiedAudioSignature
        )
        try await Task.detached { try doc.verify() }.value
        try check()
        let client = OpenAIClient(key: key, transport: openAITransport, allowance: .init(options.budgetUSD))
        let result = try await client.review(
            audio: data,
            clip: clip,
            text: text,
            selection: selection,
            keywords: keywords,
            background: background
        )
        try check()
        return result
    }
}
