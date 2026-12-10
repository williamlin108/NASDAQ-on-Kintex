/*
 * Control socket for the dashboard: non-blocking Unix stream socket, JSON lines.
 */
/* accept4 and SOCK_NONBLOCK are GNU extensions */
#define _GNU_SOURCE
#include "ctl.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

/* Create the socket at path (replacing a stale one); returns 0 or -1 with errno set. */
int ctl_open(struct ctl *c, const char *path)
{
	struct sockaddr_un sa;
	int i;

	memset(c, 0, sizeof(*c));
	for (i = 0; i < CTL_MAX_CLIENTS; i++)
		c->cl[i].fd = -1;
	if (strlen(path) >= sizeof(sa.sun_path)) {
		errno = ENAMETOOLONG;
		return -1;
	}
	snprintf(c->path, sizeof(c->path), "%s", path);
	c->lfd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (c->lfd < 0)
		return -1;
	memset(&sa, 0, sizeof(sa));
	sa.sun_family = AF_UNIX;
	memcpy(sa.sun_path, path, strlen(path) + 1);
	unlink(path);
	if (bind(c->lfd, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(c->lfd, 4) != 0) {
		close(c->lfd);
		c->lfd = -1;
		return -1;
	}
	/* only the user (and their group) may drive the replay */
	(void)chmod(path, 0660);
	return 0;
}

/* Disconnect one client. */
static void drop_client(struct ctl_client *cl)
{
	close(cl->fd);
	free(cl->out);
	memset(cl, 0, sizeof(*cl));
	cl->fd = -1;
}

/* Close all clients and remove the socket file. */
void ctl_close(struct ctl *c)
{
	int i;

	for (i = 0; i < CTL_MAX_CLIENTS; i++)
		if (c->cl[i].fd >= 0)
			drop_client(&c->cl[i]);
	if (c->lfd >= 0) {
		close(c->lfd);
		unlink(c->path);
		c->lfd = -1;
	}
}

/* Accept every waiting client that fits; extra clients are closed at once. */
static void accept_clients(struct ctl *c)
{
	int fd, i;

	while ((fd = accept4(c->lfd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC)) >= 0) {
		for (i = 0; i < CTL_MAX_CLIENTS && c->cl[i].fd >= 0; i++)
			;
		if (i == CTL_MAX_CLIENTS) {
			close(fd);
			continue;
		}
		c->cl[i].fd = fd;
		c->cl[i].out = malloc(CTL_OUT_CAP);
		if (c->cl[i].out == NULL)
			drop_client(&c->cl[i]);
	}
}

/* Write as much pending output as the socket takes; drops the client on error. */
static void flush_client(struct ctl_client *cl)
{
	while (cl->fd >= 0 && cl->out_len > 0) {
		ssize_t n = send(cl->fd, cl->out, cl->out_len, MSG_NOSIGNAL);

		if (n < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
				drop_client(cl);
			return;
		}
		memmove(cl->out, cl->out + n, cl->out_len - (size_t)n);
		cl->out_len -= (size_t)n;
	}
}

/* Read from one client and pass each complete line to on_line. */
static void read_client(struct ctl_client *cl, ctl_line_fn on_line, void *ctx)
{
	ssize_t n = recv(cl->fd, cl->in + cl->in_len, CTL_IN_LEN - 1 - cl->in_len, 0);
	char *nl;

	if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
		drop_client(cl);
		return;
	}
	if (n < 0)
		return;
	cl->in_len += (size_t)n;
	cl->in[cl->in_len] = '\0';
	while ((nl = strchr(cl->in, '\n')) != NULL) {
		*nl = '\0';
		if (nl > cl->in)
			on_line(ctx, cl->in);
		/* on_line may have sent output; the input buffer is untouched by that */
		cl->in_len -= (size_t)(nl + 1 - cl->in);
		memmove(cl->in, nl + 1, cl->in_len + 1);
	}
	if (cl->in_len == CTL_IN_LEN - 1)
		cl->in_len = 0;	/* a line longer than the buffer is thrown away */
}

/* Accept clients, read their command lines into on_line, and flush pending output. */
void ctl_poll(struct ctl *c, ctl_line_fn on_line, void *ctx)
{
	int i;

	accept_clients(c);
	for (i = 0; i < CTL_MAX_CLIENTS; i++) {
		if (c->cl[i].fd >= 0)
			read_client(&c->cl[i], on_line, ctx);
		if (c->cl[i].fd >= 0)
			flush_client(&c->cl[i]);
	}
}

/* Queue one event line (a newline is added) to every client. */
void ctl_send(struct ctl *c, const char *line)
{
	size_t len = strlen(line);
	int i;

	for (i = 0; i < CTL_MAX_CLIENTS; i++) {
		struct ctl_client *cl = &c->cl[i];

		if (cl->fd < 0)
			continue;
		if (cl->out_len + len + 1 > CTL_OUT_CAP) {
			c->dropped++;
			continue;
		}
		memcpy(cl->out + cl->out_len, line, len);
		cl->out[cl->out_len + len] = '\n';
		cl->out_len += len + 1;
	}
}
