/*
 * Control socket for the dashboard: a Unix stream socket carrying JSON lines. Clients send
 * commands (one object per line); every event line is sent to every client. Non-blocking,
 * polled from the replay loop; a client that stops reading loses lines (counted), it never
 * stalls the replay.
 */
#ifndef CTL_H
#define CTL_H

#include <stddef.h>
#include <stdint.h>

#define CTL_MAX_CLIENTS	4
#define CTL_IN_LEN	4096U
#define CTL_OUT_CAP	(4U << 20)

/* One connected client. */
struct ctl_client {
	int fd;
	char in[CTL_IN_LEN];
	size_t in_len;
	char *out;
	size_t out_len;
};

/* The listening socket and its clients. */
struct ctl {
	int lfd;
	char path[108];
	struct ctl_client cl[CTL_MAX_CLIENTS];
	uint64_t dropped;
};

/* Receives one command line (no newline). */
typedef void (*ctl_line_fn)(void *ctx, const char *line);

/* Create the socket at path (replacing a stale one); returns 0 or -1 with errno set. */
int ctl_open(struct ctl *c, const char *path);

/* Close all clients and remove the socket file. */
void ctl_close(struct ctl *c);

/* Accept clients, read their command lines into on_line, and flush pending output. */
void ctl_poll(struct ctl *c, ctl_line_fn on_line, void *ctx);

/* Queue one event line (a newline is added) to every client. */
void ctl_send(struct ctl *c, const char *line);

#endif /* CTL_H */
