/*
 * Loads ITCH 5.0 files into memory: the raw NASDAQ day files (MMDDYYYY.NASDAQ_ITCH50.gz,
 * whole market) or already-filtered plain files, both [u16 BE length][message] records.
 * With a ticker, keeps only the system events ('S') and that stock's messages, unless
 * whole_market is set (the ticker's locate is still learnt and checked). With a start time,
 * records before it are dropped except 'S' and 'R' (the stock directory the FPGA learns its
 * locate from).
 */
#ifndef ITCH_FILE_H
#define ITCH_FILE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Length-prefixed ITCH records held in memory. */
struct itch_buf {
	uint8_t *data;
	size_t size;
	uint64_t count;
};

/* Progress and result of a load. */
struct itch_load_stats {
	uint64_t file_bytes;	/* size of the file on disk */
	uint64_t read_bytes;	/* bytes of the file consumed so far (compressed for .gz) */
	uint64_t in_msgs;
	uint64_t out_msgs;
	uint64_t pre_start;	/* records dropped because they are before the start time */
	uint16_t locate;	/* stock locate of the ticker, valid when found */
	bool found;		/* the ticker's 'R' (stock directory) message was seen */
};

/* What to keep while loading. */
struct itch_load_opts {
	const char *ticker;	/* stock to find (and filter to); NULL or "" = none */
	bool whole_market;	/* keep every stock's messages, not only the ticker's */
	uint64_t start_ts;	/* ns after midnight; earlier records except S and R dropped; 0 = all */
};

/* Called about every 4 MB of input with the progress so far. */
typedef void (*itch_progress_fn)(void *ctx, const struct itch_load_stats *st);

/* Load a .gz or plain ITCH file as opts says; returns 0 or -1 with errbuf set. */
int itch_load(const char *path, const struct itch_load_opts *opts, struct itch_buf *out,
	      struct itch_load_stats *st, itch_progress_fn progress, void *ctx,
	      char *errbuf, size_t errlen);

/* Write the records as a plain length-prefixed ITCH file; returns 0 or -1. */
int itch_save(const struct itch_buf *b, const char *path);

/* Release the memory of a loaded buffer. */
void itch_free(struct itch_buf *b);

/* Read the record at *off and advance *off; returns false at the end. */
bool itch_next(const struct itch_buf *b, size_t *off, const uint8_t **msg, uint16_t *len);

#endif /* ITCH_FILE_H */
