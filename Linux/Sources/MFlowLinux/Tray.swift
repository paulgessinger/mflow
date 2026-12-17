import CGtk
import Foundation

/// MFlow's icon next to the clock, on desktops with support for status icons (StatusNotifierItem), such as Cinnamon and KDE.
final class Tray {
    enum Entry: Int32, CaseIterable { case open = 1, inbox, separator, quit }

    private static let path = "/StatusNotifierItem", menuPath = "/StatusNotifierItem/Menu"
    private static let watcher = "org.kde.StatusNotifierWatcher"
    private static let item = "org.kde.StatusNotifierItem", menu = "com.canonical.dbusmenu"
    // Its own connection to the session bus: closing that is the only way to take the icon away again.
    private let connection: OpaquePointer
    private var registrations: [guint] = []
    private var watch: guint = 0
    private let onClick: (Entry) -> Void
    private var count = 0
    private var hasNews = false
    private var pixels: [(size: Int32, data: [UInt8])] = []
    private var revision: UInt32 = 1

    init?(onClick: @escaping (Entry) -> Void) {
        guard let address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nil, nil) else { return nil }
        defer { g_free(address) }
        // As a client of a message bus.
        let flags = GDBusConnectionFlags(rawValue: 1 << 0 | 1 << 3)
        guard let connection = g_dbus_connection_new_for_address_sync(address, flags, nil, nil, nil) else { return nil }
        self.connection = connection
        self.onClick = onClick
        export()
        // Also after the desktop's panel was restarted.
        watch = g_bus_watch_name_on_connection(connection, Self.watcher, GBusNameWatcherFlags(rawValue: 0), { connection, name, _, _ in
            g_dbus_connection_call(connection, name, "/StatusNotifierWatcher", name, "RegisterStatusNotifierItem",
                                   g_variant_parse(nil, "('/StatusNotifierItem',)", nil, nil, nil), nil, GDBusCallFlags(rawValue: 0), -1, nil, nil, nil)
        }, nil, nil, nil)
    }

    isolated deinit {
        g_bus_unwatch_name(watch)
        for registration in registrations { g_dbus_connection_unregister_object(connection, registration) }
        g_dbus_connection_close_sync(connection, nil, nil)
        g_object_unref(connection.address)
    }

    func show(count: Int, hasNews: Bool, pixels: [(size: Int32, data: [UInt8])]) {
        (self.count, self.hasNews, self.pixels) = (count, hasNews, pixels)
        revision += 1
        emit(Self.path, Self.item, "NewIcon")
        emit(Self.path, Self.item, "NewToolTip")
        emit(Self.menuPath, Self.menu, "LayoutUpdated", "(uint32 \(revision), 0)")
    }

    private func emit(_ path: String, _ interface: String, _ name: String, _ values: String? = nil) {
        g_dbus_connection_emit_signal(connection, nil, path, interface, name, values.flatMap { Self.variant($0) }, nil)
    }

    // MARK: - Answering the desktop

    private func export() {
        let node = g_dbus_node_info_new_for_xml(Self.description, nil)!
        defer { g_dbus_node_info_unref(node) }
        var table = GDBusInterfaceVTable()
        table.method_call = { _, _, _, _, method, values, invocation, tray in
            nonisolated(unsafe) let (method, values, invocation, tray) = (method!, values!, invocation!, tray!)
            MainActor.assumeIsolated { Unmanaged<Tray>.fromOpaque(tray).takeUnretainedValue().call(String(cString: method), values, invocation) }
        }
        table.get_property = { _, _, _, interface, name, _, tray in
            nonisolated(unsafe) let (interface, name, tray) = (interface!, name!, tray!)
            nonisolated(unsafe) var value: OpaquePointer?
            MainActor.assumeIsolated { value = Unmanaged<Tray>.fromOpaque(tray).takeUnretainedValue().property(String(cString: name), of: String(cString: interface)) }
            return value
        }
        for (path, name) in [(Self.path, Self.item), (Self.menuPath, Self.menu)] {
            registrations.append(g_dbus_connection_register_object(connection, path, g_dbus_node_info_lookup_interface(node, name)!, &table,
                                                                   Unmanaged.passUnretained(self).toOpaque(), nil, nil))
        }
    }

    /// Values in GLib's text format.
    private static func variant(_ text: String, _ type: String? = nil) -> OpaquePointer? {
        let type = type.map { g_variant_type_new($0)! }
        defer { if let type { g_variant_type_free(type) } }
        return g_variant_parse(type, text, nil, nil, nil)
    }

    private var tooltip: String { count > 0 ? "\(count) new in the Inbox" : hasNews ? "New messages in your channels" : "Nothing new" }

    private func property(_ name: String, of interface: String) -> OpaquePointer? {
        switch name {
        case "Status": Self.variant(interface == Self.menu ? "'normal'" : "'Active'")
        case "Category": Self.variant("'Communications'")
        case "Id": Self.variant("'mflow'")
        case "Title": Self.variant("'MFlow'")
        case "WindowId": Self.variant("0", "i")
        case "ItemIsMenu": Self.variant("false")
        case "Menu": Self.variant("'\(Self.menuPath)'", "o")
        case "IconPixmap": pixmaps()
        case "OverlayIconPixmap", "AttentionIconPixmap": Self.variant("[]", "a(iiay)")
        case "ToolTip": Self.variant("('', [], 'MFlow', '\(tooltip)')", "(sa(iiay)ss)")
        case "Version": Self.variant("3", "u")
        case "TextDirection": Self.variant("'ltr'")
        default: Self.variant("''")
        }
    }

    private func pixmaps() -> OpaquePointer? {
        let byte = g_variant_type_new("y")!, type = g_variant_type_new("(iiay)")!
        defer { g_variant_type_free(byte); g_variant_type_free(type) }
        var items = pixels.map { picture -> OpaquePointer? in
            var parts = [g_variant_new_int32(picture.size), g_variant_new_int32(picture.size), picture.data.withUnsafeBytes { g_variant_new_fixed_array(byte, $0.baseAddress, gsize($0.count), 1) }]
            return g_variant_new_tuple(&parts, gsize(parts.count))
        }
        return g_variant_new_array(type, &items, gsize(items.count))
    }

    private func call(_ method: String, _ values: OpaquePointer, _ invocation: OpaquePointer) {
        func int(_ value: OpaquePointer, _ index: Int) -> Int32 {
            let child = g_variant_get_child_value(value, gsize(index))!
            defer { g_variant_unref(child) }
            return g_variant_get_int32(child)
        }
        func event(_ value: OpaquePointer) {
            let name = g_variant_get_child_value(value, 1)!
            defer { g_variant_unref(name) }
            guard String(cString: g_variant_get_string(name, nil)) == "clicked", let entry = Entry(rawValue: int(value, 0)) else { return }
            // Answer first: quitting ends the connection.
            afterLayout { [onClick] in onClick(entry) }
        }
        var answer: OpaquePointer?
        switch method {
        case "Activate", "SecondaryActivate": afterLayout { [onClick] in onClick(.open) }
        case "GetLayout": answer = Self.variant("(uint32 \(revision), \(layout(int(values, 0))))", "(u(ia{sv}av))")
        case "GetGroupProperties":
            let list = g_variant_get_child_value(values, 0)!
            defer { g_variant_unref(list) }
            let asked = (0..<Int(g_variant_n_children(list))).map { int(list, $0) }
            let shown = asked.isEmpty ? [0] + Entry.allCases.map(\.rawValue) : asked
            answer = Self.variant("([\(shown.map { "(\($0), \(properties($0)))" }.joined(separator: ", "))],)", "(a(ia{sv}))")
        case "GetProperty": answer = Self.variant("(<''>,)")
        case "Event": event(values)
        case "EventGroup":
            let list = g_variant_get_child_value(values, 0)!
            defer { g_variant_unref(list) }
            for index in 0..<g_variant_n_children(list) {
                let value = g_variant_get_child_value(list, index)!
                event(value)
                g_variant_unref(value)
            }
            answer = Self.variant("([],)", "(ai)")
        case "AboutToShow": answer = Self.variant("(false,)")
        case "AboutToShowGroup": answer = Self.variant("([], [])", "(aiai)")
        default: break
        }
        g_dbus_method_invocation_return_value(invocation, answer)
    }

    private func layout(_ id: Int32) -> String {
        let children = id == 0 ? Entry.allCases.map { "<(\($0.rawValue), \(properties($0.rawValue)), @av [])>" } : []
        return "(\(id), \(properties(id)), @av [\(children.joined(separator: ", "))])"
    }

    private func properties(_ id: Int32) -> String {
        let title: String
        switch Entry(rawValue: id) {
        case nil: return "{'children-display': <'submenu'>}"
        case .separator: return "{'type': <'separator'>}"
        case .open: title = "Open MFlow"
        case .inbox: title = count > 0 ? "Inbox (\(count))" : "Inbox"
        case .quit: title = "Quit"
        }
        return "{'label': <'\(title)'>, 'enabled': <true>, 'visible': <true>}"
    }

    private static let description = """
    <node>
      <interface name="org.kde.StatusNotifierItem">
        <property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/>
        <property name="Title" type="s" access="read"/><property name="Status" type="s" access="read"/>
        <property name="WindowId" type="i" access="read"/><property name="ItemIsMenu" type="b" access="read"/>
        <property name="Menu" type="o" access="read"/><property name="IconThemePath" type="s" access="read"/>
        <property name="IconName" type="s" access="read"/><property name="IconPixmap" type="a(iiay)" access="read"/>
        <property name="OverlayIconName" type="s" access="read"/><property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
        <property name="AttentionIconName" type="s" access="read"/><property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
        <property name="AttentionMovieName" type="s" access="read"/><property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
        <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
        <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
        <signal name="NewTitle"/><signal name="NewIcon"/><signal name="NewToolTip"/><signal name="NewStatus"><arg type="s"/></signal>
      </interface>
      <interface name="com.canonical.dbusmenu">
        <property name="Version" type="u" access="read"/><property name="TextDirection" type="s" access="read"/><property name="Status" type="s" access="read"/>
        <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/><arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
        <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/><arg type="a(ia{sv})" direction="out"/></method>
        <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
        <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="u" direction="in"/></method>
        <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
        <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
        <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/></method>
        <signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal>
        <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
      </interface>
    </node>
    """
}
