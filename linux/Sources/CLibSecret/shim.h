// The libsecret functions are variadic and Swift cannot call those, so they are wrapped here.
//
// Every wrapper returns an ONYX_SECRET_* code. With any code but OK, `*error_message` is set (unless the pointer is
// NULL) to a string that the caller frees with onyx_secret_free_string.
#ifndef ONYX_CLIBSECRET_SHIM_H
#define ONYX_CLIBSECRET_SHIM_H

#include <libsecret/secret.h>

#define ONYX_SECRET_OK 0
// No usable Secret Service: no session bus, no provider on the bus, connection refused, ...
#define ONYX_SECRET_UNAVAILABLE 1
// The service answered with an error (locked collection, prompt dismissed, ...).
#define ONYX_SECRET_FAILED 2
// No answer in time (25 s by default in GDBus), for example while KeePassXC waits for a confirmation. The service is
// there, so this must not switch the process to the file store.
#define ONYX_SECRET_TIMEOUT 3

static inline const SecretSchema *onyx_secret_schema(void) {
    static const SecretSchema schema = {
        "com.onyx.launcher",
        SECRET_SCHEMA_NONE,
        {
            {"service", SECRET_SCHEMA_ATTRIBUTE_STRING},
            {"account", SECRET_SCHEMA_ATTRIBUTE_STRING},
            {"NULL", (SecretSchemaAttributeType)0},
        },
    };
    return &schema;
}

// SECRET_ERROR means the service is there and refused. Errors from GDBus or GIO (no bus address, name has no owner,
// connection closed) mean there is no service to talk to, except for a time-out or a cancelled call.
static inline int onyx_secret_classify(GError *error, char **error_message) {
    if (error == NULL) {
        return ONYX_SECRET_OK;
    }
    int code = ONYX_SECRET_FAILED;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_TIMED_OUT) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NO_REPLY)) {
        code = ONYX_SECRET_TIMEOUT;
    } else if (error->domain != SECRET_ERROR &&
               !g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        code = ONYX_SECRET_UNAVAILABLE;
    }
    if (error_message != NULL) {
        *error_message = g_strdup(error->message != NULL ? error->message : "unknown error");
    }
    g_error_free(error);
    return code;
}

static inline void onyx_secret_free_string(char *string) {
    g_free(string);
}

static inline void onyx_secret_free_password(char *password) {
    secret_password_free(password);
}

// Replaces the item if there is one.
static inline int onyx_secret_store(const char *service, const char *account, const char *label,
                                    const char *value, char **error_message) {
    GError *error = NULL;
    secret_password_store_sync(onyx_secret_schema(), SECRET_COLLECTION_DEFAULT, label, value,
                               NULL, &error, "service", service, "account", account, NULL);
    return onyx_secret_classify(error, error_message);
}

// OK with `*value == NULL` means there is no such item. The caller frees `*value` with onyx_secret_free_password.
static inline int onyx_secret_lookup(const char *service, const char *account, char **value,
                                     char **error_message) {
    GError *error = NULL;
    *value = secret_password_lookup_sync(onyx_secret_schema(), NULL, &error, "service", service,
                                         "account", account, NULL);
    return onyx_secret_classify(error, error_message);
}

// Removing a missing item is OK.
static inline int onyx_secret_clear(const char *service, const char *account, char **error_message) {
    GError *error = NULL;
    secret_password_clear_sync(onyx_secret_schema(), NULL, &error, "service", service, "account",
                               account, NULL);
    return onyx_secret_classify(error, error_message);
}

#endif
