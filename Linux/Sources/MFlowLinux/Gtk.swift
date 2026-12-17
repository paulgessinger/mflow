import CGtk
import Foundation

typealias Widget = UnsafeMutablePointer<GtkWidget>

/// GTK types arrive in Swift as typed or opaque pointers. Both convert to what a function expects.
nonisolated protocol ObjectPointer { var address: UnsafeMutableRawPointer { get } }
nonisolated extension UnsafeMutablePointer: ObjectPointer { var address: UnsafeMutableRawPointer { UnsafeMutableRawPointer(self) } }
nonisolated extension OpaquePointer: ObjectPointer { var address: UnsafeMutableRawPointer { UnsafeMutableRawPointer(self) } }

nonisolated func cast<T>(_ pointer: some ObjectPointer) -> UnsafeMutablePointer<T> { pointer.address.assumingMemoryBound(to: T.self) }
nonisolated func cast(_ pointer: some ObjectPointer) -> OpaquePointer { OpaquePointer(pointer.address) }

// MARK: - Signals

struct SignalArguments {
    let values: UnsafePointer<GValue>
    let result: UnsafeMutablePointer<GValue>?

    func object(_ index: Int) -> OpaquePointer { OpaquePointer(g_value_get_object(values + index)) }
    func string(_ index: Int) -> String { g_value_get_string(values + index).map { String(cString: $0) } ?? "" }
    func uint(_ index: Int) -> UInt32 { g_value_get_uint(values + index) }
    func double(_ index: Int) -> Double { g_value_get_double(values + index) }
    func boxed<T>(_ index: Int) -> UnsafeMutablePointer<T> { g_value_get_boxed(values + index).assumingMemoryBound(to: T.self) }
    /// For signals that ask whether the event was handled.
    func reply(_ handled: Bool) { if let result { g_value_set_boolean(result, handled ? 1 : 0) } }
}

private final class Handler {
    let body: (SignalArguments) -> Void
    init(_ body: @escaping (SignalArguments) -> Void) { self.body = body }
}

/// GTK emits every signal on the main thread. The handler lives as long as the object.
func connect(_ object: some ObjectPointer, _ signal: String, _ body: @escaping (SignalArguments) -> Void) {
    let handler = Unmanaged.passRetained(Handler(body)).toOpaque()
    let closure = g_closure_new_simple(guint(MemoryLayout<GClosure>.size), handler)!
    g_closure_set_marshal(closure) { closure, result, _, values, _, _ in
        nonisolated(unsafe) let (handler, result, values) = (closure!.pointee.data!, result, values!)
        MainActor.assumeIsolated {
            Unmanaged<Handler>.fromOpaque(handler).takeUnretainedValue().body(SignalArguments(values: values, result: result))
        }
    }
    g_closure_add_finalize_notifier(closure, handler) { handler, _ in Unmanaged<AnyObject>.fromOpaque(handler!).release() }
    g_signal_connect_closure(object.address, signal, closure, 0)
}

func connect(_ object: some ObjectPointer, _ signal: String, _ body: @escaping () -> Void) { connect(object, signal) { (_: SignalArguments) in body() } }

private final class IdleWork {
    let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
}

/// Runs after GTK has finished its current work, including layout.
func afterLayout(_ body: @escaping () -> Void) {
    let box = Unmanaged.passRetained(IdleWork(body)).toOpaque()
    g_idle_add_full(G_PRIORITY_LOW, { box in
        nonisolated(unsafe) let box = box!
        MainActor.assumeIsolated {
            Unmanaged<IdleWork>.fromOpaque(box).takeRetainedValue().body()
        }
        return 0
    }, box, nil)
}

/// Builds the popover of a menu button each time it opens.
func createPopover(of button: Widget, _ make: @escaping () -> Widget) {
    let box = Unmanaged.passRetained(IdleWork { gtk_menu_button_set_popover(cast(button), make()) }).toOpaque()
    gtk_menu_button_set_create_popup_func(cast(button), { _, box in
        nonisolated(unsafe) let box = box!
        MainActor.assumeIsolated { Unmanaged<IdleWork>.fromOpaque(box).takeUnretainedValue().body() }
    }, box, { Unmanaged<AnyObject>.fromOpaque($0!).release() })
}

private final class ReadyWork {
    let body: (OpaquePointer) -> Void
    init(_ body: @escaping (OpaquePointer) -> Void) { self.body = body }
}

/// Pass these two as the callback and its data to GTK's asynchronous functions.
nonisolated let whenReady: GAsyncReadyCallback = { _, result, work in
    nonisolated(unsafe) let (result, work) = (result!, work!)
    MainActor.assumeIsolated { Unmanaged<ReadyWork>.fromOpaque(work).takeRetainedValue().body(result) }
}
func then(_ body: @escaping (OpaquePointer) -> Void) -> UnsafeMutableRawPointer { Unmanaged.passRetained(ReadyWork(body)).toOpaque() }

/// Keeps a widget alive while something loads for it.
func whileAlive(_ widget: Widget, _ work: @escaping () async -> Void) {
    g_object_ref(widget)
    Task {
        await work()
        g_object_unref(widget)
    }
}

/// Collects changes that arrive together, such as names and messages, into one redraw.
final class Updates<Change: Hashable> {
    private var pending: Set<Change> = []
    private let apply: (Set<Change>) -> Void
    init(_ apply: @escaping (Set<Change>) -> Void) { self.apply = apply }
    // Swift 6.3 crashes while compiling the implicit deinitializer of a generic main-actor class.
    nonisolated deinit {}

    func add(_ change: Change) {
        if pending.isEmpty {
            Task { [weak self] in
                guard let self, !self.pending.isEmpty else { return }
                let changes = self.pending
                self.pending = []
                self.apply(changes)
            }
        }
        pending.insert(change)
    }
}

/// The window a widget is in.
func window(of widget: Widget) -> UnsafeMutablePointer<GtkWindow>? { gtk_widget_get_root(widget).map { cast($0) } }

func position(_ x: Double, _ y: Double, in widget: Widget, from other: Widget) -> (x: Double, y: Double) {
    var point = graphene_point_t(x: Float(x), y: Float(y)), found = graphene_point_t()
    return gtk_widget_compute_point(other, widget, &point, &found) != 0 ? (Double(found.x), Double(found.y)) : (x, y)
}

// MARK: - Building widgets

func vertical(_ children: Widget..., spacing: Int32 = 0) -> Widget { box(GTK_ORIENTATION_VERTICAL, spacing, children) }
func horizontal(_ children: Widget..., spacing: Int32 = 0) -> Widget { box(GTK_ORIENTATION_HORIZONTAL, spacing, children) }

private func box(_ orientation: GtkOrientation, _ spacing: Int32, _ children: [Widget]) -> Widget {
    let box = gtk_box_new(orientation, spacing)!
    for child in children { gtk_box_append(cast(box), child) }
    return box
}

func label(_ text: String, _ classes: String...) -> Widget {
    let label = gtk_label_new(text)!
    gtk_label_set_xalign(cast(label), 0)
    return label.styled(classes)
}

func button(icon: String, tooltip: String, _ action: @escaping () -> Void) -> Widget {
    let button = gtk_button_new_from_icon_name(icon)!
    gtk_widget_set_tooltip_text(button, tooltip)
    connect(button, "clicked", action)
    return button.styled(["flat"])
}

func button(_ title: String, _ classes: String..., action: @escaping () -> Void) -> Widget {
    let button = gtk_button_new_with_label(title)!
    connect(button, "clicked", action)
    return button.styled(classes)
}

extension UnsafeMutablePointer where Pointee == GtkWidget {
    @discardableResult func styled(_ classes: [String]) -> Self {
        for name in classes where !name.isEmpty { gtk_widget_add_css_class(self, name) }
        return self
    }

    @discardableResult func aligned(_ horizontal: GtkAlign? = nil, _ vertical: GtkAlign? = nil) -> Self {
        if let horizontal { gtk_widget_set_halign(self, horizontal) }
        if let vertical { gtk_widget_set_valign(self, vertical) }
        return self
    }

    @discardableResult func expanding(_ horizontal: Bool = true, _ vertical: Bool = false) -> Self {
        gtk_widget_set_hexpand(self, horizontal ? 1 : 0)
        gtk_widget_set_vexpand(self, vertical ? 1 : 0)
        return self
    }

    @discardableResult func margins(top: Int32 = 0, bottom: Int32 = 0, start: Int32 = 0, end: Int32 = 0) -> Self {
        gtk_widget_set_margin_top(self, top)
        gtk_widget_set_margin_bottom(self, bottom)
        gtk_widget_set_margin_start(self, start)
        gtk_widget_set_margin_end(self, end)
        return self
    }

    @discardableResult func ellipsized() -> Self {
        gtk_label_set_ellipsize(cast(self), PANGO_ELLIPSIZE_END)
        return self
    }
}

/// A scrolling list that creates widgets only for visible rows and updates just the rows that changed.
final class KeyedList<Row: Hashable & Identifiable> where Row.ID == String {
    let widget: Widget
    private(set) var rows: [Row] = []
    /// The widgets of the rows on screen and close to it.
    private(set) var shown: [String: Widget] = [:]
    private let store: OpaquePointer
    private let selection: OpaquePointer
    private let selects: Bool
    private var isUpdating = false

    init(selects: Bool, isSelectable: @escaping (Row) -> Bool = { _ in true }, onSelect: @escaping (Row) -> Void = { _ in }, make: @escaping (Row) -> Widget) {
        self.selects = selects
        store = cast(g_list_store_new(gtk_string_object_get_type()))
        // The selection takes over this reference, and the store must outlive it.
        g_object_ref(store.address)
        selection = selects ? cast(gtk_single_selection_new(store)) : cast(gtk_no_selection_new(store))
        let factory = gtk_signal_list_item_factory_new()!
        widget = gtk_list_view_new(selection, factory)!
        // Rows take their natural height, which is what lets pictures shrink with the window.
        gtk_scrollable_set_vscroll_policy(cast(widget), GTK_SCROLL_NATURAL)
        if selects {
            gtk_single_selection_set_autoselect(selection, 0)
            gtk_single_selection_set_can_unselect(selection, 1)
            connect(selection, "notify::selected") { [weak self] in
                guard let self, !self.isUpdating else { return }
                let index = Int(gtk_single_selection_get_selected(self.selection))
                if self.rows.indices.contains(index) { onSelect(self.rows[index]) }
            }
        }
        connect(factory, "bind") { [weak self] arguments in
            let item = arguments.object(1)
            let index = Int(gtk_list_item_get_position(item))
            guard let self, self.rows.indices.contains(index) else { return }
            let row = self.rows[index]
            gtk_list_item_set_selectable(item, selects && isSelectable(row) ? 1 : 0)
            gtk_list_item_set_activatable(item, 0)
            gtk_list_item_set_focusable(item, selects && isSelectable(row) ? 1 : 0)
            let child = make(row)
            gtk_list_item_set_child(item, child)
            self.shown[row.id] = child
        }
        connect(factory, "unbind") { [weak self] arguments in
            let child = gtk_list_item_get_child(arguments.object(1))
            if let self, let id = self.shown.first(where: { $0.value == child })?.key { self.shown[id] = nil }
            gtk_list_item_set_child(arguments.object(1), nil)
        }
    }

    // Swift 6.3 crashes while compiling the implicit deinitializer of a generic main-actor class.
    nonisolated deinit {}

    func update(_ new: [Row], selected: String? = nil) {
        isUpdating = true
        defer { isUpdating = false }
        if new != rows {
            let shared = min(new.count, rows.count)
            var start = 0
            while start < shared, new[start] == rows[start] { start += 1 }
            var end = 0
            while end < shared - start, new[new.count - 1 - end] == rows[rows.count - 1 - end] { end += 1 }
            let removed = rows.count - start - end
            rows = new
            let added = new[start..<(new.count - end)].map { gtk_string_object_new($0.id)! }
            var items: [UnsafeMutableRawPointer?] = added.map { cast($0).address }
            g_list_store_splice(store, guint(start), guint(removed), &items, guint(items.count))
            for item in added { g_object_unref(cast(item).address) }
        }
        if selects {
            let index = selected.flatMap { id in rows.firstIndex { $0.id == id } }
            gtk_single_selection_set_selected(selection, index.map(guint.init) ?? GTK_INVALID_LIST_POSITION)
        }
    }
}
