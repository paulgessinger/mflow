import CGtk
import Foundation
import MFlowChat

/// The menu for choosing which team the sidebar shows. Teams with news come first.
final class TeamList {
    let popover = gtk_popover_new()!
    private let list = gtk_list_box_new()!
    private let search = gtk_search_entry_new()!
    private let files: Files
    private var teams: [Team] = []
    private var selected: String?
    private var ids: [String] = []

    init(files: Files, onChoose: @escaping (String) -> Void) {
        self.files = files
        gtk_search_entry_set_placeholder_text(cast(search), "Find a team")
        list.styled(["teams"])
        gtk_list_box_set_selection_mode(cast(list), GTK_SELECTION_NONE)
        let scroller = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_propagate_natural_height(cast(scroller), 1)
        gtk_scrolled_window_set_max_content_height(cast(scroller), 440)
        gtk_scrolled_window_set_child(cast(scroller), list)
        let content = vertical(search, scroller, spacing: 6)
        gtk_widget_set_size_request(content, 280, -1)
        gtk_popover_set_child(cast(popover), content)
        connect(list, "row-activated") { [weak self] arguments in
            let index = Int(gtk_list_box_row_get_index(cast(arguments.object(1))))
            if let self, self.ids.indices.contains(index) { onChoose(self.ids[index]) }
        }
        connect(search, "search-changed") { [weak self] in self?.fill() }
        connect(search, "activate") { [weak self] in if let id = self?.ids.first { onChoose(id) } }
    }

    func show(_ teams: [Team], selected: String?) {
        self.teams = teams
        self.selected = selected
        gtk_widget_set_visible(search, teams.count > 6 ? 1 : 0)
        gtk_editable_set_text(cast(search), "")
        fill()
    }

    private func fill() {
        let text = String(cString: gtk_editable_get_text(cast(search))).trimmingCharacters(in: .whitespaces)
        let found = teams.filter { text.isEmpty || $0.name.localizedStandardContains(text) }
        gtk_list_box_remove_all(cast(list))
        ids = []
        if text.isEmpty { add("", Self.allTeamsIcon(), "All Teams", nil, isSelected: selected == nil) }
        for team in found.filter(\.hasNews) + found.filter({ !$0.hasNews }) {
            let news = team.mentions > 0 ? (team.mentions == 1 ? "1 mention" : "\(team.mentions) mentions")
                : team.unreadChannels == 1 ? "1 channel with news" : "\(team.unreadChannels) channels with news"
            add(team.id, files.teamIcon(team, size: 26), team.name, team.hasNews ? news : nil, isSelected: team.id == selected)
        }
        if found.isEmpty { gtk_list_box_set_placeholder(cast(list), label("No team matches", "dimmed").margins(top: 12, bottom: 12, start: 12)) }
    }

    private func add(_ id: String, _ icon: Widget, _ name: String, _ news: String?, isSelected: Bool) {
        let title = label(name).ellipsized()
        let text = vertical(title).expanding().aligned(nil, GTK_ALIGN_CENTER)
        if let news {
            title.styled(["unread"])
            gtk_box_append(cast(text), label(news, "dimmed", "caption"))
        }
        let line = horizontal(icon, text, spacing: 10)
        if isSelected { gtk_box_append(cast(line), gtk_image_new_from_icon_name("object-select-symbolic")) }
        gtk_list_box_append(cast(list), line)
        ids.append(id)
    }

    static func allTeamsIcon() -> Widget {
        let icon = gtk_image_new_from_icon_name("view-grid-symbolic")!.styled(["all-teams"]).aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(icon, 24, 24)
        return icon
    }
}
