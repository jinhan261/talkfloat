import SwiftUI
import AppKit
import SayloriCore
import UniformTypeIdentifiers

struct LibraryView: View {
    @ObservedObject var model: SessionModel
    @State private var index = MeetingIndex()
    @State private var documents: [MeetingDocument] = []
    @State private var selected: URL?
    @State private var query = ""
    @State private var refresh = UUID()
    @State private var loading = false
    @State private var message = ""
    @State private var trashCandidate: MeetingDocument?
    @State private var copied: URL?
    @State private var exporting = false
    @State private var match = 0
    @State private var matches = 0
    @State private var renaming: MeetingDocument?
    @State private var newTitle = ""
    var examples: [MeetingDocument] = []
    private var current: MeetingDocument? { documents.first { $0.url == selected } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索日期、标题、应用或会议内容", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                            .foregroundStyle(.secondary).accessibilityLabel("清除搜索")
                    }
                }.padding(9).modifier(CardSurface())
                Button("打开文件夹") { model.openArchiveFolder() }.disabled(model.shield)
                PanelIcon(icon: "arrow.clockwise", label: "刷新") { refresh = UUID() }
            }.padding(14)
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.red).padding(.bottom, 10)
            }
            Divider()
            if loading && documents.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let current {
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(days) { group in
                                Text(dayTitle(group.id)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 11).padding(.top, 8).accessibilityAddTraits(.isHeader)
                                ForEach(group.items) { doc in row(doc) }
                            }
                        }.padding(8)
                    }.frame(width: 244)
                    Divider()
                    detail(current).id(current.url)
                }
            } else {
                ContentUnavailableView(query.isEmpty ? "暂无已结束的会议" : "没有匹配的会议",
                    systemImage: query.isEmpty ? "text.bubble" : "magnifyingglass",
                    description: Text(query.isEmpty ? "会议结束后，可在这里查阅保存的文字。" : "试试其他关键词。"))
            }
        }.frame(minWidth: 700, minHeight: 420).background(Brand.surface).tint(Brand.accent)
            .task(id: LibraryRequest(folder: model.archiveDirectory, query: query, revision: refresh)) { await load() }
            .onChange(of: model.hasMeeting) { _, active in if !active { refresh = UUID() } }
            .onChange(of: model.recoveryError) { _, error in if error.isEmpty { refresh = UUID() } }
            .onChange(of: model.phase) { _, phase in if phase == .idle || phase == .failed { refresh = UUID() } }
            .alert("移到废纸篓？", isPresented: Binding(get: { trashCandidate != nil }, set: { if !$0 { trashCandidate = nil } }), presenting: trashCandidate) { doc in
                Button("移到废纸篓", role: .destructive) { trash(doc) }
                Button("取消", role: .cancel) {}
            } message: { doc in Text("“\(doc.title)”对应的会议文件也会从记录文件夹移走。") }
            .alert("会议标题", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { doc in
                TextField(doc.source, text: $newTitle)
                Button("保存") { rename(doc, to: newTitle) }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("标题写入这份 Markdown 记录。留空则恢复为音源名称。") }
    }

    private func row(_ doc: MeetingDocument) -> some View {
        Button {
            if selected != doc.url { match = 0 }
            selected = doc.url
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(doc.displayName).lineLimit(1).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selected == doc.url ? Brand.accent : .primary)
                    Spacer(minLength: 2)
                    Text(String(doc.started.dropFirst(11).prefix(5))).font(.system(size: 11))
                        .monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                Text(doc.excerpt(query)).font(.system(size: 12)).lineLimit(2)
                    .foregroundStyle(.secondary).lineSpacing(2)
            }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .background(selected == doc.url ? Brand.accent.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(QuietButtonStyle()).accessibilityValue(selected == doc.url ? "已选中" : "")
            .contextMenu { Button("修改标题…") { beginRename(doc) } }
    }

    private func detail(_ doc: MeetingDocument) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(doc.displayName).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text([doc.name == nil ? nil : doc.source, doc.started, length(doc), doc.status].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if !query.isEmpty { matchControls }
                PanelIcon(icon: "pencil", label: "修改标题…") { beginRename(doc) }
                PanelIcon(icon: copied == doc.url ? "checkmark" : "doc.on.doc", label: "复制全文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(doc.markdown, forType: .string)
                    copied = doc.url
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = nil }
                }
                PanelIcon(icon: "square.and.arrow.up", label: "导出 Markdown…") { export(doc) }.disabled(exporting)
                PanelIcon(icon: "trash", label: "移到废纸篓…") { trashCandidate = doc }
                    .disabled(doc.url == model.archiveURL && (model.hasMeeting || !model.archiveError.isEmpty))
            }
            Divider()
            TranscriptText(document: doc, query: query, match: match) { count in
                matches = count
                if match >= count { match = 0 }
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Brand.card)
            .onChange(of: query) { _, _ in match = 0 }
    }

    private var matchControls: some View {
        HStack(spacing: 2) {
            Text(matches == 0 ? "正文无匹配" : "\(match + 1)/\(matches)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            PanelIcon(icon: "chevron.up", label: "上一处匹配") { match = (match - 1 + matches) % matches }
                .disabled(matches < 2).keyboardShortcut("g", modifiers: [.command, .shift])
            PanelIcon(icon: "chevron.down", label: "下一处匹配") { match = (match + 1) % matches }
                .disabled(matches < 2).keyboardShortcut("g", modifiers: .command)
        }
    }

    private struct Day: Identifiable {
        let id: String
        var items: [MeetingDocument]
    }
    /// Newest day first, in the order the index already uses.
    private var days: [Day] {
        var result: [Day] = []
        for doc in documents {
            if result.last?.id == doc.day { result[result.count - 1].items.append(doc) }
            else { result.append(Day(id: doc.day, items: [doc])) }
        }
        return result
    }

    private func dayTitle(_ day: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: day) else { return day }
        if Calendar.current.isDateInToday(date) { return "今天" }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return day
    }

    private func length(_ doc: MeetingDocument) -> String? {
        guard let seconds = doc.duration else { return nil }
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "不到 1 分钟" }
        return minutes < 60 ? "\(minutes) 分钟" : "\(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    private func beginRename(_ doc: MeetingDocument) {
        newTitle = doc.name ?? ""
        renaming = doc
    }

    private func rename(_ doc: MeetingDocument, to title: String) {
        guard !model.shield else { return }
        do {
            let updated = try MeetingLibrary.rename(doc, to: title, in: model.archiveDirectory)
            if let index = documents.firstIndex(where: { $0.url == doc.url }) { documents[index] = updated }
            refresh = UUID()
        } catch { message = "无法修改标题，请刷新并检查文件权限。" }
    }

    private struct LibraryRequest: Equatable {
        let folder: URL
        let query: String
        let revision: UUID
    }
    private func load() async {
        guard !model.shield else { return }
        if model.reviewOnly {
            documents = examples
            selected = examples.first?.url
            return
        }
        loading = true
        message = ""
        let folder = model.archiveDirectory, term = query
        do {
            if !term.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
            let results = try await index.search(in: folder, revision: refresh, query: term)
            try Task.checkCancellation()
            documents = results
            if !documents.contains(where: { $0.url == selected }) {
                selected = documents.first(where: { $0.url == model.archiveURL })?.url ?? documents.first?.url
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            documents = []
            message = "无法读取会议记录，请在设置里检查文件夹。"
        }
        loading = false
    }

    private func export(_ doc: MeetingDocument) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = doc.url.lastPathComponent
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.prompt = "导出"
        exporting = true
        panel.begin { response in
            exporting = false
            guard response == .OK, let url = panel.url, !model.shield else { return }
            do { try Data(doc.markdown.utf8).write(to: url, options: .atomic) }
            catch { message = "导出失败，请检查目标文件夹。" }
        }
    }
    private func trash(_ doc: MeetingDocument) {
        guard !model.shield, model.archiveError.isEmpty || model.archiveURL != doc.url else { return }
        do {
            try MeetingLibrary.moveToTrash(doc, in: model.archiveDirectory)
            if model.archiveURL == doc.url { model.archiveURL = nil }
            refresh = UUID()
        } catch { message = "无法移到废纸篓，请刷新并检查文件权限。" }
    }
}
