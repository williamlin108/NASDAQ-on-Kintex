/*
 * Loads ITCH 5.0 files (gzip or plain) into memory, optionally filtered to one ticker.
 */
#include "itch_file.h"
#include "wire.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <zlib.h>

#define READ_CHUNK	(4U << 20)

/* State of one filtering load. */
struct loader {
	struct itch_buf *out;
	struct itch_load_stats *st;
	size_t cap;
	uint8_t stock[ITCH_STOCK_LEN];
	bool find;		/* a ticker was given: learn its locate */
	bool filter;		/* keep only that ticker's messages (and S) */
	uint64_t start_ts;	/* drop records before this ITCH time except S and R; 0 = off */
};

/* Append one record to the output buffer, growing it as needed; returns -1 when out of memory. */
static int append_record(struct loader *ld, const uint8_t *msg, uint16_t len)
{
	struct itch_buf *b = ld->out;

	if (b->size + 2U + len > ld->cap) {
		size_t ncap = ld->cap ? ld->cap * 2U : (16U << 20);
		uint8_t *p = realloc(b->data, ncap);

		if (p == NULL)
			return -1;
		b->data = p;
		ld->cap = ncap;
	}
	put_ben(b->data + b->size, len, 2);
	memcpy(b->data + b->size + 2, msg, len);
	b->size += 2U + len;
	b->count++;
	ld->st->out_msgs++;
	return 0;
}

/* Say whether a record is before the start time and not needed then (only S and R are). */
static bool before_start(const struct loader *ld, const uint8_t *msg, uint16_t len)
{
	/* H is not kept: a halt without its (skipped) reopening cross would pause the FPGA for good */
	return ld->start_ts != 0 && len >= 11 && msg[0] != 'S' && msg[0] != 'R' &&
	       ben(msg + 5, 6) < ld->start_ts;
}

/* Decide whether a record passes the ticker filter, learning the locate from the ticker's 'R'. */
static bool keep_record(struct loader *ld, const uint8_t *msg, uint16_t len)
{
	struct itch_load_stats *st = ld->st;

	if (before_start(ld, msg, len)) {
		st->pre_start++;
		return false;
	}
	if (ld->find && !st->found && len >= 19 && msg[0] == 'R' &&
	    memcmp(msg + 11, ld->stock, ITCH_STOCK_LEN) == 0) {
		st->locate = be16(msg + 1);
		st->found = true;
	}
	if (!ld->filter)
		return true;
	if (len < 11)
		return false;
	if (msg[0] == 'S')
		return true;
	return st->found && be16(msg + 1) == st->locate;
}

/* Consume all complete records in buf; returns bytes consumed, or -1 when out of memory. */
static long consume(struct loader *ld, const uint8_t *buf, size_t n)
{
	size_t off = 0;

	while (off + 2 <= n) {
		uint16_t len = be16(buf + off);

		if (off + 2U + len > n)
			break;
		ld->st->in_msgs++;
		if (keep_record(ld, buf + off + 2, len) &&
		    append_record(ld, buf + off + 2, len) != 0)
			return -1;
		off += 2U + len;
	}
	return (long)off;
}

/* Read the whole gz/plain stream through the filter; returns 0 or -1 with errbuf set. */
static int read_stream(gzFile gz, struct loader *ld, itch_progress_fn progress, void *ctx,
		       char *errbuf, size_t errlen)
{
	uint8_t *buf = malloc(READ_CHUNK + 65536U);
	size_t have = 0;
	int n;

	if (buf == NULL) {
		snprintf(errbuf, errlen, "out of memory");
		return -1;
	}
	while ((n = gzread(gz, buf + have, READ_CHUNK)) > 0) {
		long used = consume(ld, buf, have + (size_t)n);

		if (used < 0) {
			snprintf(errbuf, errlen, "out of memory after %llu records",
				 (unsigned long long)ld->st->out_msgs);
			free(buf);
			return -1;
		}
		/* a record split across two reads is carried to the front of the buffer */
		have = have + (size_t)n - (size_t)used;
		memmove(buf, buf + used, have);
		ld->st->read_bytes = (uint64_t)gzoffset(gz);
		if (progress)
			progress(ctx, ld->st);
	}
	free(buf);
	if (n < 0) {
		int zerr;

		snprintf(errbuf, errlen, "read error: %s", gzerror(gz, &zerr));
		return -1;
	}
	if (have != 0) {
		snprintf(errbuf, errlen, "file ends in the middle of a record (%zu bytes left)", have);
		return -1;
	}
	return 0;
}

/* Load a .gz or plain ITCH file as opts says; returns 0 or -1 with errbuf set. */
int itch_load(const char *path, const struct itch_load_opts *opts, struct itch_buf *out,
	      struct itch_load_stats *st, itch_progress_fn progress, void *ctx,
	      char *errbuf, size_t errlen)
{
	struct loader ld;
	struct stat sb;
	gzFile gz;
	int rc;

	memset(out, 0, sizeof(*out));
	memset(st, 0, sizeof(*st));
	memset(&ld, 0, sizeof(ld));
	ld.out = out;
	ld.st = st;
	ld.find = opts->ticker != NULL && opts->ticker[0] != '\0';
	ld.filter = ld.find && !opts->whole_market;
	ld.start_ts = opts->start_ts;
	wire_stock(ld.stock, opts->ticker);
	if (stat(path, &sb) != 0) {
		snprintf(errbuf, errlen, "cannot open %s", path);
		return -1;
	}
	st->file_bytes = (uint64_t)sb.st_size;
	/* gzopen also reads plain files, so filtered .itch files load the same way */
	gz = gzopen(path, "rb");
	if (gz == NULL) {
		snprintf(errbuf, errlen, "cannot open %s", path);
		return -1;
	}
	gzbuffer(gz, 1U << 20);
	rc = read_stream(gz, &ld, progress, ctx, errbuf, errlen);
	gzclose(gz);
	if (rc == 0 && ld.find && !st->found) {
		snprintf(errbuf, errlen, "ticker %s not found (no stock directory 'R' message)",
			 opts->ticker);
		rc = -1;
	}
	if (rc != 0)
		itch_free(out);
	return rc;
}

/* Write the records as a plain length-prefixed ITCH file; returns 0 or -1. */
int itch_save(const struct itch_buf *b, const char *path)
{
	FILE *f = fopen(path, "wb");
	int rc = 0;

	if (f == NULL)
		return -1;
	if (b->size != 0 && fwrite(b->data, 1, b->size, f) != b->size)
		rc = -1;
	if (fclose(f) != 0)
		rc = -1;
	return rc;
}

/* Release the memory of a loaded buffer. */
void itch_free(struct itch_buf *b)
{
	free(b->data);
	memset(b, 0, sizeof(*b));
}

/* Read the record at *off and advance *off; returns false at the end. */
bool itch_next(const struct itch_buf *b, size_t *off, const uint8_t **msg, uint16_t *len)
{
	uint16_t n;

	if (*off + 2 > b->size)
		return false;
	n = be16(b->data + *off);
	if (*off + 2U + n > b->size)
		return false;
	*msg = b->data + *off + 2;
	*len = n;
	*off += 2U + n;
	return true;
}
