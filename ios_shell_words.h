#pragma once

#include <stdbool.h>
#include <string.h>

// Advance one shell character. Return true only for unquoted, unescaped
// bytes, so every operator scan sees the same boundaries as word decoding.
static inline bool ios_shell_step(const char **cursor, char *quote, char **output) {
    const char *p = *cursor;
    char c = *p++;
    bool plain = !*quote;
    if (c == *quote || (!*quote && (c == '\'' || c == '"'))) {
        *quote = *quote ? 0 : c;
        plain = false;
    } else {
        if (c == '\\' && *p && (!*quote || (*quote == '"' && strchr("$`\"\\", *p)))) {
            c = *p++;
            plain = false;
        }
        if (output) *(*output)++ = c;
    }
    *cursor = p;
    return plain;
}

static inline char *ios_shell_find(const char *text, const char *token) {
    if (!text || !token) return NULL;
    size_t length = strlen(token);
    char quote = 0;
    while (*text) {
        const char *start = text;
        if (ios_shell_step(&text, &quote, NULL) && !strncmp(start, token, length))
            return (char *)start;
    }
    return NULL;
}

static inline char *unquoteArgument(char *word) {
    char quote = 0;
    char *out = word;
    const char *p = word;
    while (*p) ios_shell_step(&p, &quote, &out);
    *out = 0;
    return word;
}
