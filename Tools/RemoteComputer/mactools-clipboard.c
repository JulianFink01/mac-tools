#include <gtk/gtk.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define MAX_BYTES (16 * 1024 * 1024)
#define MAX_LINE ((MAX_BYTES + 2) / 3 * 4 + 256)
#define MAX_TYPES 32
#define TEXT_TYPE "text/plain;charset=utf-8"

typedef struct {
    GPtrArray *names;
    GPtrArray *data;
} ClipboardData;

static gboolean is_mime(const char *name) {
    return strlen(name) <= 160 && strchr(name, '/') &&
        !strpbrk(name, "\r\n\t") && strcmp(name, "text/uri-list") &&
        strcmp(name, "x-special/gnome-copied-files");
}

static int get_clipboard(GtkClipboard *clipboard) {
    GdkAtom *targets;
    gint count;
    if (!gtk_clipboard_wait_for_targets(clipboard, &targets, &count))
        return 0;

    guint total = 0;
    guint entries = 0;
    gchar *text = gtk_clipboard_wait_for_text(clipboard);
    if (text) {
        gsize length = strlen(text);
        if (length <= MAX_BYTES) {
            gchar *encoded = g_base64_encode((const guchar *)text, length);
            printf("%s\t%s\n", TEXT_TYPE, encoded);
            g_free(encoded);
            total = (guint)length;
            entries++;
        }
        g_free(text);
    }
    for (gint i = 0; i < count && entries < MAX_TYPES; i++) {
        gchar *name = gdk_atom_name(targets[i]);
        if (name && is_mime(name) && !g_str_has_prefix(name, "text/plain")) {
            GtkSelectionData *item = gtk_clipboard_wait_for_contents(clipboard, targets[i]);
            if (item) {
                gint length = gtk_selection_data_get_length(item);
                if (length >= 0 && (guint)length <= MAX_BYTES - total) {
                    gchar *encoded = g_base64_encode(gtk_selection_data_get_data(item), (gsize)length);
                    printf("%s\t%s\n", name, encoded);
                    g_free(encoded);
                    total += (guint)length;
                    entries++;
                }
                gtk_selection_data_free(item);
            }
        }
        g_free(name);
    }
    g_free(targets);
    return ferror(stdout) ? 1 : 0;
}

static void provide_data(GtkClipboard *clipboard, GtkSelectionData *selection, guint index, gpointer context) {
    (void)clipboard;
    ClipboardData *payload = context;
    GBytes *value = g_ptr_array_index(payload->data, index);
    gsize length;
    gconstpointer bytes = g_bytes_get_data(value, &length);
    gtk_selection_data_set(selection, gtk_selection_data_get_target(selection), 8, bytes, (gint)length);
}

static void lose_clipboard(GtkClipboard *clipboard, gpointer context) {
    (void)clipboard;
    (void)context;
    if (gtk_main_level()) gtk_main_quit();
}

static ClipboardData read_payload(void) {
    ClipboardData clipboard = {g_ptr_array_new_with_free_func(g_free), g_ptr_array_new_with_free_func((GDestroyNotify)g_bytes_unref)};
    char *line = g_malloc(MAX_LINE + 2);
    gsize total = 0;
    while (clipboard.names->len < MAX_TYPES && fgets(line, MAX_LINE + 2, stdin)) {
        char *separator = strchr(line, '\t');
        char *end = strchr(line, '\n');
        if (!separator || !end || separator > end) break;
        *separator = *end = '\0';
        if (!is_mime(line)) continue;
        gsize length;
        guchar *data = g_base64_decode(separator + 1, &length);
        if (length > MAX_BYTES - total) {
            g_free(data);
            break;
        }
        total += length;
        g_ptr_array_add(clipboard.names, g_strdup(line));
        g_ptr_array_add(clipboard.data, g_bytes_new_take(data, length));
    }
    g_free(line);
    return clipboard;
}

static int own_clipboard(ClipboardData *payload) {
    int response[2];
    if (!payload->names->len || pipe(response) != 0) return 1;
    pid_t child = fork();
    if (child < 0) return 1;
    if (child > 0) {
        close(response[1]);
        char confirmation = 0;
        ssize_t length;
        do { length = read(response[0], &confirmation, 1); } while (length < 0 && errno == EINTR);
        close(response[0]);
        return length == 1 && confirmation == '1' ? 0 : 1;
    }

    close(response[0]);
    if (setsid() < 0) _exit(1);
    int devnull = open("/dev/null", O_RDWR);
    if (devnull < 0 || dup2(devnull, STDIN_FILENO) < 0 ||
        dup2(devnull, STDOUT_FILENO) < 0 || dup2(devnull, STDERR_FILENO) < 0) _exit(1);
    if (devnull > STDERR_FILENO) close(devnull);
    alarm(8);
    if (!gtk_init_check(NULL, NULL)) _exit(1);
    GtkClipboard *clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    GtkTargetEntry entries[MAX_TYPES + 2];
    guint count = 0;
    gboolean alternative_text_targets = FALSE;
    for (guint index = 0; index < payload->names->len; index++) {
        gchar *name = g_ptr_array_index(payload->names, index);
        entries[count++] = (GtkTargetEntry){ name, 0, index };
        if (!alternative_text_targets && !strcmp(name, TEXT_TYPE)) {
            alternative_text_targets = TRUE;
            entries[count++] = (GtkTargetEntry){ "UTF8_STRING", 0, index };
            entries[count++] = (GtkTargetEntry){ "text/plain", 0, index };
        }
    }
    if (!gtk_clipboard_set_with_data(clipboard, entries, count, provide_data, lose_clipboard, payload)) _exit(1);
    gtk_clipboard_set_can_store(clipboard, entries, (gint)count);
    if (write(response[1], "1", 1) != 1) _exit(1);
    close(response[1]);
    alarm(0);
    gtk_main();
    _exit(0);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    g_setenv("DISPLAY", ":0", FALSE);
    g_setenv("GDK_BACKEND", "x11", TRUE);
    if (!strcmp(argv[1], "get")) {
        alarm(8);
        if (!gtk_init_check(NULL, NULL)) return 1;
        return get_clipboard(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD));
    }
    if (!strcmp(argv[1], "set")) {
        alarm(12);
        ClipboardData payload = read_payload();
        return own_clipboard(&payload);
    }
    return 2;
}
