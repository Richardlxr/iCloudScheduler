import SwiftUI

struct LocalNotesView: View {
    @ObservedObject var model: AppModel
    @ViewState private var query = ""
    @ViewState private var deleting: LocalNote?
    private var notes: [LocalNote] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? model.localNotes : model.localNotes.filter { $0.body.localizedCaseInsensitiveContains(key) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索本机小记", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("清空搜索")
                }
            }.padding(8).appCard().padding(.horizontal, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if notes.isEmpty {
                        ContentUnavailableView(model.localNotes.isEmpty ? "暂无小记" : "没有匹配的小记", systemImage: "note.text",
                                               description: Text("输入文字后点“存为小记”，随时可以回来查看。"))
                    }
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                if note.id == model.recentNoteID {
                                    Label("已保存在本机", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                                Text(note.created.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                                Spacer()
                                Button("带回输入框") { model.useNote(note) }.buttonStyle(.link)
                                    .disabled(!model.text.isEmpty || !model.attachments.isEmpty || model.needsOriginalAttachment || !model.drafts.isEmpty)
                                    .help("保留小记，带回输入框后由你决定是否提交给模型")
                                Button { deleting = note } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("删除这条小记")
                            }.font(.caption)
                            Text(note.body).textSelection(.enabled).font(.body).fixedSize(horizontal: false, vertical: true)
                        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).appCard()
                    }
                }.padding(16)
            }
            Divider()
            HStack {
                Label("只保存在本机，不提醒，保留到删除", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(model.text.isEmpty ? "再记一件" : "返回输入") { model.returnToInput() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            }.padding(14).background(AppStyle.surface)
        }
        .confirmationDialog("删除这条本机小记？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除小记", role: .destructive) { if let item = deleting { model.deleteNote(item) }; deleting = nil }
            Button("取消", role: .cancel) { deleting = nil }
        }
    }
}
