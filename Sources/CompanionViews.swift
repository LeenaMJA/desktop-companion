import SwiftUI

struct CompanionView: View {
    @ObservedObject var store: CompanionStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.displayName)
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    Text(store.showSettings ? "Settings" : store.provider.title)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if !store.showSettings {
                    Button("New chat") { store.clearConversation() }
                        .disabled(store.lines.isEmpty && !store.isBusy)
                }
                Button(store.showSettings ? "Done" : "Settings") {
                    store.cancelVoice()
                    store.showSettings.toggle()
                }
                .disabled(store.isBusy)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            Divider()
            if store.showSettings {
                SettingsView(store: store)
            } else {
                conversation
            }
        }
        .frame(minWidth: 510, minHeight: 510)
        .sheet(item: pendingReview) { review in
            switch review {
            case let .file(edit):
                FileReviewView(review: edit, resolve: store.resolveReview)
            case let .desktop(action):
                DesktopReviewView(review: action, resolve: store.resolveReview, showTarget: store.showReviewTarget)
            }
        }
    }

    private var pendingReview: Binding<CompanionReview?> {
        let presentedID = store.review?.id
        return Binding(get: { store.review }, set: { value in
            if value == nil, let presentedID, store.review?.id == presentedID {
                store.resolveReview(approved: false)
            }
        })
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if store.lines.isEmpty {
                            Text(store.connectedKeys.contains(store.provider) ?
                                 "Type a message or use Talk to dictate." :
                                 "Add an API key in Settings to start chatting.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(store.lines) { line in
                            chatLine(line)
                                .id(line.id)
                        }
                        if store.isBusy {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(store.review == nil ? "Working…" : "Waiting for your review…")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }
                    .padding(20)
                }
                .onChange(of: store.lines.count) { _, _ in proxy.scrollTo("latest", anchor: .bottom) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Picker("Model provider", selection: $store.provider) {
                        ForEach(CompanionProvider.allCases, id: \.self) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(store.isBusy || store.hasVoiceSession)
                    Text("Changing provider starts a new chat.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if store.speakReplies {
                        Button("Stop speaking") { store.stopSpeech() }
                    }
                }
                if !store.folders.isEmpty {
                    Toggle("Use selected folders for this message", isOn: $store.useFiles)
                        .toggleStyle(.checkbox)
                        .disabled(store.isBusy)
                    if store.useFiles {
                        Text("The selected provider can receive filenames and contents it reads.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle("Use Mac apps for this message", isOn: $store.useDesktop)
                    .toggleStyle(.checkbox)
                    .disabled(store.isBusy)
                TextEditor(text: $store.draft)
                    .font(.system(size: 14))
                    .frame(height: 74)
                    .padding(4)
                    .background(.background)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.30)))
                    .accessibilityLabel("Message")
                    .disabled(store.hasVoiceSession)
                HStack {
                    Button {
                        store.toggleVoice()
                    } label: {
                        Label(store.isRecording ? "Stop listening" : "Talk", systemImage: store.isRecording ? "stop.circle" : "mic")
                    }
                    .disabled(store.isBusy || (store.hasVoiceSession && !store.isRecording))
                    if store.hasVoiceSession {
                        Button("Cancel voice") { store.cancelVoice() }
                    }
                    Text(store.notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if store.isBusy {
                        Button("Stop") { store.stopRequest() }
                    } else {
                        Button("Send") { store.send() }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.hasVoiceSession || store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .keyboardShortcut(.return, modifiers: [.command])
                    }
                }
            }
            .padding(18)
        }
    }

    private func chatLine(_ line: ChatLine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch line.kind {
            case .user: Text("You").font(.caption.weight(.semibold))
            case .assistant: Text(store.displayName).font(.caption.weight(.semibold))
            case .activity, .error: EmptyView()
            }
            Text(line.text)
                .textSelection(.enabled)
                .foregroundStyle(line.kind == .error ? Color.red : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(line.kind == .user || line.kind == .assistant ? 11 : 0)
        .background {
            if line.kind == .user {
                RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.10))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsView: View {
    @ObservedObject var store: CompanionStore
    @State private var proposedName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Your companion").font(.headline)
                    HStack {
                        TextField("Choose a name", text: $proposedName)
                            .accessibilityLabel("Companion name")
                            .onSubmit(saveName)
                        Button("Save name", action: saveName)
                    }
                    Toggle("Speak replies aloud", isOn: $store.speakReplies)
                }
                Divider()
                ForEach(CompanionProvider.allCases, id: \.self) { provider in
                    ConnectionView(store: store, provider: provider)
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Obsidian and local files").font(.headline)
                    Text("Choose your Obsidian vault or other folders. You’ll see the original and proposed text before each write.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(store.folders.contains { $0.id == "vault" } ? "Change Obsidian vault…" : "Choose Obsidian vault…") {
                            store.chooseFolder(asVault: true)
                        }
                        Button("Add folder…") { store.chooseFolder(asVault: false) }
                    }
                    if !store.folderNotice.isEmpty {
                        Text(store.folderNotice).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(store.folders) { folder in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.title).fontWeight(.medium)
                                Text(folder.url.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button("Remove") { store.removeFolder(folder) }
                                .accessibilityLabel("Remove \(folder.title)")
                        }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Mac app control").font(.headline)
                    Text("Allow Accessibility to inspect app controls and approve typing or clicks from chat.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        if store.desktopAccessEnabled {
                            Label("Accessibility enabled", systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Enable Accessibility…") { store.requestDesktopAccess() }
                            Button("Check access") { store.refreshDesktopAccess() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .onAppear {
            proposedName = store.name
            store.refreshDesktopAccess()
        }
    }

    private func saveName() {
        store.name = String(proposedName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(42))
        proposedName = store.name
    }
}

private struct DesktopReviewView: View {
    let review: DesktopReview
    let resolve: (Bool) -> Void
    let showTarget: (pid_t) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.title)
                .font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    item("App", review.app)
                    if let window = review.window, !window.isEmpty { item("Window", window) }
                    if let destination = review.destination { item("Page or link", destination) }
                    if let control = review.control { item("Control", control) }
                    if let text = review.text { item("Text to enter", text.isEmpty ? "(clear the field)" : text) }
                    if !review.visibleFields.isEmpty {
                        Text("Visible fields").font(.caption.weight(.semibold))
                        ForEach(Array(review.visibleFields.enumerated()), id: \.offset) { _, field in
                            item(field.label, field.text)
                        }
                    }
                    if let explanation = review.explanation {
                        Text(explanation).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 310)
            HStack {
                if let target = review.targetPID { Button("Show app") { showTarget(target) } }
                Spacer()
                Button("Decline") { resolve(false) }
                    .keyboardShortcut(.cancelAction)
                Button(review.approvalLabel) { resolve(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 475)
    }

    private func item(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ConnectionView: View {
    @ObservedObject var store: CompanionStore
    let provider: CompanionProvider
    @State private var model = ""
    @State private var key = ""

    private var keyPage: URL {
        URL(string: provider == .claude ? "https://platform.claude.com/keys/api-keys" : "https://platform.openai.com/api-keys")!
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(provider.title).font(.headline)
                Spacer()
                Link("Get an API key", destination: keyPage)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("API key")
                    SecureField(store.connectedKeys.contains(provider) ? "Saved in Keychain" : "Paste your API key", text: $key)
                        .accessibilityLabel("\(provider.title) API key")
                }
                GridRow {
                    Text("Model")
                    TextField(provider.defaultModel, text: $model)
                        .accessibilityLabel("\(provider.title) model")
                }
            }
            HStack {
                Button("Save") {
                    if store.saveConnection(provider, model: model, newKey: key) { key = "" }
                }
                Button("Check connection") { store.checkConnection(provider) }
                    .disabled(!store.connectedKeys.contains(provider))
                if store.connectedKeys.contains(provider) {
                    Button("Remove key") { store.removeKey(for: provider) }
                }
            }
            if let status = store.connectionNotes[provider] {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .onAppear { model = store.model(for: provider) }
    }
}

private struct FileReviewView: View {
    let review: EditReview
    let resolve: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.edit.previousContent == nil ? "Review new file" : "Review file edit")
                .font(.title2.weight(.semibold))
            Text("\(review.folder)/\(review.edit.relativePath)")
                .font(.callout.monospaced())
                .textSelection(.enabled)
            HStack(alignment: .top, spacing: 12) {
                if let old = review.edit.previousContent { preview("Current", old) }
                preview("Proposed", review.edit.newContent)
            }
            HStack {
                Spacer()
                Button("Decline") { resolve(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Approve and save") { resolve(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 525, idealWidth: 680, minHeight: 385, idealHeight: 470)
    }

    private func preview(_ title: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ScrollView([.horizontal, .vertical]) {
                Text(content.isEmpty ? "(empty)" : content)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.10)))
        }
        .frame(maxWidth: .infinity)
    }
}
