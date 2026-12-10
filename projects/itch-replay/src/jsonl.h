/*
 * Minimal JSON helpers for the one-line, flat command objects of the control API
 * ({"cmd":"load","path":"/data/x.gz","ticker":"QQQ"}) and for escaping strings in events.
 */
#ifndef JSONL_H
#define JSONL_H

#include <stdbool.h>
#include <stddef.h>

/* Copy src into dst as JSON string content (no quotes), always NUL-terminated. */
void json_escape(char *dst, size_t dstlen, const char *src);

/* Find "key":"value" in a flat object and unescape value into out; returns false if absent. */
bool json_get_str(const char *line, const char *key, char *out, size_t outlen);

/* Find "key":number (or true/false) in a flat object; returns false if absent. */
bool json_get_num(const char *line, const char *key, double *out);

#endif /* JSONL_H */
