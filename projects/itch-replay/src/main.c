/*
 * Host DPDK ITCH 5.0 MoldUDP64 streamer and OUCH 4.2 virtual exchange benchmark.
 * Build and run with ./run; pass "-- --itch-file <path>" to stream and benchmark,
 * or run with no app arguments to print port summaries and exit cleanly.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <rte_common.h>
#include <rte_eal.h>

#include "dpdk_io.h"

/* Print command-line usage for application arguments after EAL's "--". */
static void print_usage(const char *prog)
{
	printf("usage: %s [EAL args] -- [--itch-file PATH] [--paced] [--speed MULT]\n"
	       "       [--max-msgs N] [--udp-port PORT] [--ouch-port PORT]\n"
	       "       [--ticker SYM] [--locate ID] [--drain-ms MS] [--active-syn]\n",
	       prog);
}

/* Parse an unsigned integer CLI option value, exiting on invalid input. */
static uint32_t parse_u32_arg(const char *flag, const char *val)
{
	char *end = NULL;
	unsigned long v;

	if (val == NULL || val[0] == '\0')
		rte_exit(EXIT_FAILURE, "missing value for %s\n", flag);
	v = strtoul(val, &end, 0);
	if (end == NULL || *end != '\0' || v > 0xFFFFFFFFUL)
		rte_exit(EXIT_FAILURE, "invalid integer '%s' for %s\n", val, flag);
	return (uint32_t)v;
}

/* Parse string or floating-point CLI key/value options; returns 1 if matched, -1 otherwise. */
static int apply_str_option(const char *arg, const char *next, struct dpdk_replay_cfg *cfg)
{
	if (strcmp(arg, "--itch-file") == 0 || strcmp(arg, "--file") == 0) {
		if (next == NULL)
			rte_exit(EXIT_FAILURE, "missing path after %s\n", arg);
		cfg->itch_file = next;
		return 1;
	}
	if (strcmp(arg, "--ticker") == 0) {
		if (next == NULL)
			rte_exit(EXIT_FAILURE, "missing ticker after --ticker\n");
		cfg->ticker = next;
		return 1;
	}
	if (strcmp(arg, "--speed") == 0) {
		if (next == NULL)
			rte_exit(EXIT_FAILURE, "missing multiplier after --speed\n");
		cfg->speed_mult = strtod(next, NULL);
		return 1;
	}
	return -1;
}

/* Parse integer CLI key/value options; returns 1 if matched, -1 otherwise. */
static int apply_u32_option(const char *arg, const char *next, struct dpdk_replay_cfg *cfg)
{
	if (strcmp(arg, "--locate") == 0)
		cfg->locate = (uint16_t)parse_u32_arg(arg, next);
	else if (strcmp(arg, "--udp-port") == 0)
		cfg->udp_dst_port = (uint16_t)parse_u32_arg(arg, next);
	else if (strcmp(arg, "--ouch-port") == 0)
		cfg->ouch_host_port = (uint16_t)parse_u32_arg(arg, next);
	else if (strcmp(arg, "--drain-ms") == 0)
		cfg->drain_ms = parse_u32_arg(arg, next);
	else if (strcmp(arg, "--port-tx") == 0)
		cfg->port_itch_tx = (uint16_t)parse_u32_arg(arg, next);
	else if (strcmp(arg, "--port-ouch") == 0)
		cfg->port_ouch_io = (uint16_t)parse_u32_arg(arg, next);
	else if (strcmp(arg, "--max-msgs") == 0) {
		uint32_t m = parse_u32_arg(arg, next);

		cfg->max_msgs_per_pkt = (m == 0 || m > 64U) ? 64U : (uint16_t)m;
	} else {
		return -1;
	}
	return 1;
}

/* Parse application arguments following EAL initialization into cfg. */
static void parse_app_args(int argc, char **argv, struct dpdk_replay_cfg *cfg)
{
	int i;

	dpdk_default_replay_cfg(cfg);
	for (i = 1; i < argc; i++) {
		const char *arg = argv[i];
		const char *next = (i + 1 < argc) ? argv[i + 1] : NULL;
		int used;

		if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
			print_usage(argv[0]);
			exit(0);
		}
		if (strcmp(arg, "--pace") == 0 || strcmp(arg, "--paced") == 0) {
			cfg->paced = true;
			continue;
		}
		if (strcmp(arg, "--active-syn") == 0) {
			cfg->active_syn = true;
			continue;
		}
		used = apply_str_option(arg, next, cfg);
		if (used < 0)
			used = apply_u32_option(arg, next, cfg);
		if (used < 0)
			rte_exit(EXIT_FAILURE, "unknown option '%s'\n", arg);
		i += used;
	}
}

/* Initialize DPDK EAL, report open ports, and run the ITCH/OUCH benchmark if requested. */
int main(int argc, char **argv)
{
	struct dpdk_replay_cfg cfg;
	int rc = 0;
	int consumed = rte_eal_init(argc, argv);
	if (consumed < 0)
		rte_exit(EXIT_FAILURE, "EAL init failed\n");

	parse_app_args(argc - consumed, argv + consumed, &cfg);
	dpdk_print_all_ports();
	if (cfg.itch_file != NULL && dpdk_run_replay_benchmark(&cfg) != 0)
		rc = EXIT_FAILURE;

	if (rte_eal_cleanup() != 0)
		rte_exit(EXIT_FAILURE, "EAL cleanup failed\n");
	return rc;
}
