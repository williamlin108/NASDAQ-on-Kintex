/*
 * Minimal JSON helpers for flat, one-line command objects.
 */
#include "jsonl.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Copy src into dst as JSON string content (no quotes), always NUL-terminated. */
void json_escape(char *dst, size_t dstlen, const char *src)
{
	size_t o = 0;

	for (; *src != '\0' && o + 7 < dstlen; src++) {
		unsigned char ch = (unsigned char)*src;

		if (ch == '"' || ch == '\\') {
			dst[o++] = '\\';
			dst[o++] = (char)ch;
		} else if (ch < 0x20) {
			o += (size_t)snprintf(dst + o, dstlen - o, "\\u%04x", ch);
		} else {
			dst[o++] = (char)ch;
		}
	}
	dst[o] = '\0';
}

/* Return a pointer just past "key": (skipping spaces), or NULL. */
static const char *find_value(const char *line, const char *key)
{
	size_t klen = strlen(key);
	const char *p = line;

	while ((p = strchr(p, '"')) != NULL) {
		if (strncmp(p + 1, key, klen) == 0 && p[1 + klen] == '"') {
			p += klen + 2;
			while (*p == ' ' || *p == '\t')
				p++;
			if (*p != ':')
				return NULL;
			p++;
			while (*p == ' ' || *p == '\t')
				p++;
			return p;
		}
		p++;
	}
	return NULL;
}

/* Find "key":"value" in a flat object and unescape value into out; returns false if absent. */
bool json_get_str(const char *line, const char *key, char *out, size_t outlen)
{
	const char *p = find_value(line, key);
	size_t o = 0;

	if (p == NULL || *p != '"' || outlen == 0)
		return false;
	for (p++; *p != '\0' && *p != '"' && o + 1 < outlen; p++) {
		/* only \" \\ \/ escapes are expected in paths and tickers */
		if (*p == '\\' && p[1] != '\0')
			p++;
		out[o++] = *p;
	}
	out[o] = '\0';
	return *p == '"';
}

/* Find "key":number (or true/false) in a flat object; returns false if absent. */
bool json_get_num(const char *line, const char *key, double *out)
{
	const char *p = find_value(line, key);
	char *end;

	if (p == NULL)
		return false;
	if (strncmp(p, "true", 4) == 0) {
		*out = 1;
		return true;
	}
	if (strncmp(p, "false", 5) == 0) {
		*out = 0;
		return true;
	}
	*out = strtod(p, &end);
	return end != p;
}
