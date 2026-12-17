#pragma once
#include <adwaita.h>
#include <gdk/x11/gdkx.h>
#include <glib-unix.h>
#include <glycin-gtk4.h>
#include <glycin.h>
#include <libsecret/secret.h>
#include <webkit/webkit.h>

// libdispatch exports these so that another event loop can drain the main queue, as CoreFoundation does.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

// Swift cannot call variadic functions, so the few that MFlow needs are wrapped here.

/// A web view that keeps cookies and other site data in memory only.
static inline GtkWidget *mflow_private_web_view(void) {
    WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
    GtkWidget *view = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW, "network-session", session, NULL));
    g_object_unref(session);
    return view;
}

/// A web view for drawing PDFs. It can only load `mflow-pdf` addresses, which `serve` answers.
static inline GtkWidget *mflow_pdf_view(WebKitURISchemeRequestCallback serve, gpointer data, GDestroyNotify destroy) {
    WebKitWebContext *context = webkit_web_context_new();
    webkit_web_context_register_uri_scheme(context, "mflow-pdf", serve, data, destroy);
    WebKitSecurityManager *security = webkit_web_context_get_security_manager(context);
    webkit_security_manager_register_uri_scheme_as_secure(security, "mflow-pdf");
    webkit_security_manager_register_uri_scheme_as_cors_enabled(security, "mflow-pdf");
    WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
    GtkWidget *view = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW, "web-context", context, "network-session", session, NULL));
    g_object_unref(session);
    g_object_unref(context);
    return view;
}

// GTK has no replacement for its X11 functions yet.
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
static inline gboolean mflow_is_x11(void) { return GDK_IS_X11_DISPLAY(gdk_display_get_default()); }

/// Panels such as Cinnamon's show this picture for the window instead of the app's icon. NULL brings that back.
static inline void mflow_window_set_panel_icon(GtkWindow *window, const char *path) {
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
    if (surface == NULL || !GDK_IS_X11_SURFACE(surface)) return;
    Display *display = gdk_x11_display_get_xdisplay(gdk_surface_get_display(surface));
    Atom name = XInternAtom(display, "_NET_WM_XAPP_ICON_NAME", False);
    if (path == NULL) XDeleteProperty(display, gdk_x11_surface_get_xid(surface), name);
    else XChangeProperty(display, gdk_x11_surface_get_xid(surface), name, XInternAtom(display, "UTF8_STRING", False), 8,
                         PropModeReplace, (const unsigned char *)path, (int)strlen(path));
}

/// Brings a window to the front after a click outside of MFlow, such as on a notification.
static inline void mflow_window_present(GtkWindow *window) {
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
    if (surface != NULL && GDK_IS_X11_SURFACE(surface)) gdk_x11_surface_set_user_time(surface, gdk_x11_get_server_time(surface));
    gtk_window_present(window);
}
G_GNUC_END_IGNORE_DEPRECATIONS

static const SecretSchema mflow_session_schema = {
    "com.paulgessinger.MFlow.session", SECRET_SCHEMA_NONE, {{"kind", SECRET_SCHEMA_ATTRIBUTE_STRING}, {NULL, 0}}
};
static inline gboolean mflow_session_store(const char *secret) {
    return secret_password_store_sync(&mflow_session_schema, SECRET_COLLECTION_DEFAULT, "MFlow session", secret, NULL, NULL, "kind", "session", NULL);
}
/// Free the result with secret_password_free.
static inline char *mflow_session_lookup(void) {
    return secret_password_lookup_sync(&mflow_session_schema, NULL, NULL, "kind", "session", NULL);
}
static inline void mflow_session_clear(void) {
    secret_password_clear_sync(&mflow_session_schema, NULL, NULL, "kind", "session", NULL);
}
