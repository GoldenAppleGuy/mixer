// Mixer's logs: append a line, and keep each file under a size limit. When a file reaches the limit, its
// newest half is kept (cut at a line start), so the lines just before a problem are never lost.
// Call from one serial queue per file.
#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static __attribute__((unused)) void mxLogAppend(const char *path, const char *line, off_t limit) {
    if (!path || !line) return;
    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > limit) {
        FILE *in = fopen(path, "r");
        if (in) {
            off_t keep = limit / 2;
            char *buf = malloc((size_t)keep + 1);
            size_t n = 0;
            if (buf && fseeko(in, st.st_size - keep, SEEK_SET) == 0) n = fread(buf, 1, (size_t)keep, in);
            fclose(in);
            char *start = buf ? memchr(buf, '\n', n) : NULL;
            FILE *out = fopen(path, "w");
            if (out) {
                if (start) fwrite(start + 1, 1, n - (size_t)(start + 1 - buf), out);
                fclose(out);
            }
            free(buf);
        }
    }
    FILE *f = fopen(path, "a");
    if (!f) return;
    fputs(line, f);
    fputc('\n', f);
    fclose(f);
}
