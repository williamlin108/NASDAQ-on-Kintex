/*
 * itch-filter: cuts one stock out of a raw NASDAQ ITCH 5.0 day file (.gz or plain) into a
 * small plain file that itch-replay loads in a moment. No DPDK needed.
 * Usage: itch-filter IN --ticker SYM --out OUT
 * Prints JSON lines: {"progress":0.42,...} while reading, then {"done":true,...} or
 * {"error":"..."} (exit 1). The dashboard reads these to show import progress.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "itch_file.h"
#include "jsonl.h"

/* Program arguments. */
struct args {
	const char *in;
	const char *out;
	const char *ticker;
};

/* Print an error as a JSON line and exit with status 1. */
static void die(const char *msg)
{
	char e[512];

	json_escape(e, sizeof(e), msg);
	printf("{\"error\":\"%s\"}\n", e);
	exit(1);
}

/* Parse the command line into a. */
static void parse_args(int argc, char **argv, struct args *a)
{
	int i;

	memset(a, 0, sizeof(*a));
	for (i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--ticker") == 0 && i + 1 < argc)
			a->ticker = argv[++i];
		else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc)
			a->out = argv[++i];
		else if (argv[i][0] != '-' && a->in == NULL)
			a->in = argv[i];
		else
			die("usage: itch-filter IN --ticker SYM --out OUT");
	}
	if (a->in == NULL || a->out == NULL || a->ticker == NULL)
		die("usage: itch-filter IN --ticker SYM --out OUT");
}

/* Print one progress line. */
static void on_progress(void *ctx, const struct itch_load_stats *st)
{
	double frac = st->file_bytes ? (double)st->read_bytes / (double)st->file_bytes : 0.0;

	(void)ctx;
	printf("{\"progress\":%.4f,\"in_msgs\":%llu,\"out_msgs\":%llu}\n", frac,
	       (unsigned long long)st->in_msgs, (unsigned long long)st->out_msgs);
	fflush(stdout);
}

/* Filter the input file to the ticker and write the result. */
int main(int argc, char **argv)
{
	struct itch_load_stats st;
	struct itch_load_opts o = { 0 };
	struct itch_buf b;
	struct args a;
	char err[256];

	parse_args(argc, argv, &a);
	o.ticker = a.ticker;
	if (itch_load(a.in, &o, &b, &st, on_progress, NULL, err, sizeof(err)) != 0)
		die(err);
	if (itch_save(&b, a.out) != 0)
		die("cannot write the output file");
	printf("{\"done\":true,\"records\":%llu,\"in_msgs\":%llu,\"locate\":%u}\n",
	       (unsigned long long)b.count, (unsigned long long)st.in_msgs, st.locate);
	itch_free(&b);
	return 0;
}
