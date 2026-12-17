#pragma once
#include <curl/curl.h>
#include <sys/eventfd.h>

#if LIBCURL_VERSION_NUM < 0x075600
#error "MFlow needs libcurl 7.86 or newer for WebSockets. Build it in the GNOME Flatpak SDK."
#endif

// Swift cannot call curl's variadic functions, so wrap the few options MFlow sets.
static inline CURLcode mflow_curl_set_long(CURL *curl, CURLoption option, long value) {
    return curl_easy_setopt(curl, option, value);
}
static inline CURLcode mflow_curl_set_string(CURL *curl, CURLoption option, const char *value) {
    return curl_easy_setopt(curl, option, value);
}
static inline CURLcode mflow_curl_set_headers(CURL *curl, struct curl_slist *headers) {
    return curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
}
/// A nonzero result from the callback aborts the connection attempt.
static inline CURLcode mflow_curl_set_progress(CURL *curl, curl_xferinfo_callback callback, void *context) {
    CURLcode code = curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, callback);
    if (code == CURLE_OK) code = curl_easy_setopt(curl, CURLOPT_XFERINFODATA, context);
    if (code == CURLE_OK) code = curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    return code;
}
static inline CURLcode mflow_curl_socket(CURL *curl, curl_socket_t *socket) {
    return curl_easy_getinfo(curl, CURLINFO_ACTIVESOCKET, socket);
}

/// Lets another thread interrupt poll(). Swift's Glibc module does not include eventfd.
static inline int mflow_event_descriptor(void) {
    return eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
}
