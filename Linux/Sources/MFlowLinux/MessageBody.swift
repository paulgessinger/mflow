import CGtk
import Foundation
import MFlowChat

extension Shared {
    /// Formatted text with the server's own emoji, whose IDs `images` gives by name.
    func body(_ text: RichText, _ classes: String..., emoji images: [String: String] = [:]) -> Widget {
        let body = label("").styled(classes)
        gtk_label_set_wrap(cast(body), 1)
        gtk_label_set_wrap_mode(cast(body), PANGO_WRAP_WORD_CHAR)
        gtk_label_set_selectable(cast(body), 1)
        gtk_label_set_markup(cast(body), text.markup)
        // Skip keyboard focus, which would select the whole text.
        gtk_widget_set_focusable(body, 0)
        connect(body, "activate-link") { arguments in
            let address = arguments.string(1)
            if MessageText.isSafeLink(address) { openInBrowser(address, over: body) }
            arguments.reply(true)
        }
        return text.emoji.isEmpty ? body : place(text.emoji, images, over: body, size: text.isOnlyEmoji ? 34 : 20)
    }

    /// Labels cannot contain images. Reserve room in the text for the server's own emoji and lay them on top.
    private func place(_ names: [String], _ images: [String: String], over body: Widget, size: Int32) -> Widget {
        let unit = PANGO_SCALE
        var room = PangoRectangle(x: 0, y: -size * 4 / 5 * unit, width: (size + 2) * unit, height: size * unit)
        let attributes = pango_attr_list_new()
        var offsets: [Int32] = []
        var offset: Int32 = 0
        for scalar in String(cString: gtk_label_get_text(cast(body))).unicodeScalars {
            let length = Int32(UTF8.width(scalar))
            if scalar == RichText.placeholder {
                offsets.append(offset)
                let shape = pango_attr_shape_new(&room, &room)!
                shape.pointee.start_index = guint(offset)
                shape.pointee.end_index = guint(offset + length)
                pango_attr_list_insert(attributes, shape)
            }
            offset += length
        }
        gtk_label_set_attributes(cast(body), attributes)
        pango_attr_list_unref(attributes)

        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(cast(overlay), body)
        var places: [OpaquePointer: Int32] = [:]
        for (name, offset) in zip(names, offsets) {
            guard let id = images[name] else { continue }
            let image = files.emoji(id, name: name, size: size)
            places[cast(image)] = offset
            gtk_overlay_add_overlay(cast(overlay), image)
        }
        connect(overlay, "get-child-position") { arguments in
            guard let offset = places[arguments.object(1)] else { arguments.reply(false); return }
            var character = PangoRectangle()
            pango_layout_index_to_pos(gtk_label_get_layout(cast(body)), offset, &character)
            var x: Int32 = 0, y: Int32 = 0
            gtk_label_get_layout_offsets(cast(body), &x, &y)
            let origin = position(Double(x + character.x / unit), Double(y + character.y / unit), in: overlay, from: body)
            let spare = max(0, character.height / unit - size) / 2
            let place: UnsafeMutablePointer<GdkRectangle> = arguments.boxed(2)
            place.pointee = GdkRectangle(x: Int32(origin.x) + 1, y: Int32(origin.y) + spare, width: size, height: size)
            arguments.reply(true)
        }
        return overlay
    }
}
