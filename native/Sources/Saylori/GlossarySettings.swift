import SwiftUI
import SayloriCore

struct GlossarySettings: View {
    @ObservedObject var model: SessionModel
    @State private var english = ""
    @State private var translation = ""
    @State private var editing: String?
    @FocusState private var focus: Field?
    private enum Field { case english, translation }
    private var entry: MeetingGlossary.Entry? {
        .init(english: english, translation: translation)
    }
    private var validation: String? {
        if editing == nil && model.terms.count >= MeetingGlossary.limit { return "已达 100 条，请先删除不需要的术语。" }
        if english.isEmpty || translation.isEmpty { return nil }
        guard let entry else { return "每栏最多 64 个字，请填写英文词组和中英文译名。" }
        if model.terms.contains(where: { $0.english != editing && $0.english.caseInsensitiveCompare(entry.english) == .orderedSame }) {
            return "已有这个术语，请编辑已有译名。"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom, spacing: 8) {
                field("英文", "例：Project Atlas", $english, .english)
                    .onSubmit { focus = .translation }
                Image(systemName: "arrow.right").foregroundStyle(.secondary).frame(height: 38).accessibilityHidden(true)
                field("显示为", "例：地图计划", $translation, .translation).onSubmit(save)
                Button(action: save) {
                    Text(editing == nil ? "添加" : "保存").frame(width: 62)
                }.buttonStyle(PanelActionStyle(primary: entry != nil && validation == nil))
                    .disabled(entry == nil || validation != nil)
            }.disabled(!model.canChangeMode)
            if !model.canChangeMode {
                Text("请在会议或声音测试结束后编辑。").foregroundStyle(.secondary)
            } else if let validation {
                Label(validation, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if editing != nil {
                Button("取消编辑", action: reset).buttonStyle(.link)
            }
            Divider()
            if model.terms.isEmpty {
                Label("例如，把 QBR 译成「季度业务回顾」。", systemImage: "lightbulb")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.terms, id: \.english) { item in
                        HStack(spacing: 10) {
                            Text(item.english).frame(maxWidth: .infinity, alignment: .leading)
                            Text(item.translation).frame(maxWidth: .infinity, alignment: .leading)
                            Button("编辑") {
                                editing = item.english
                                english = item.english
                                translation = item.translation
                                focus = .translation
                            }.buttonStyle(.link).accessibilityLabel("编辑 " + item.english)
                            Button(role: .destructive) {
                                model.updateTerms(model.terms.filter { $0.english != item.english })
                                if editing == item.english { reset() }
                            } label: {
                                Image(systemName: "trash").frame(width: 24, height: 26)
                            }.buttonStyle(.borderless).help("删除术语").accessibilityLabel("删除 " + item.english)
                        }.padding(.horizontal, 12).padding(.vertical, 7)
                            .background(editing == item.english ? Brand.accent.opacity(0.08) : .clear)
                        if item != model.terms.last { Divider().padding(.horizontal, 12) }
                    }
                }.modifier(CardSurface()).disabled(!model.canChangeMode)
            }
            Text("下次本机翻译时，定稿会优先采用这些译名。\n术语仅保存在本机。IT、US 等易混淆的缩写请用大写。")
                .foregroundStyle(.primary.opacity(0.72)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 12))
    }

    private func field(_ label: String, _ prompt: String, _ binding: Binding<String>, _ id: Field) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).fontWeight(.medium)
            TextField(prompt, text: binding).focused($focus, equals: id)
                .textFieldStyle(.plain).padding(.horizontal, 9).frame(height: 38).modifier(CardSurface())
                .overlay(RoundedRectangle(cornerRadius: Brand.radius).stroke(focus == id ? Brand.accent : .clear, lineWidth: 1.5))
                .accessibilityLabel(label)
        }
    }

    private func reset() {
        editing = nil
        english = ""
        translation = ""
        focus = .english
    }

    private func save() {
        guard let entry, model.canChangeMode, validation == nil else { return }
        var terms = model.terms
        if let editing, let index = terms.firstIndex(where: { $0.english == editing }) {
            terms[index] = entry
        } else { terms.insert(entry, at: 0) }
        model.updateTerms(terms)
        reset()
    }
}
