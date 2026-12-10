/*
 * itch-replay: streams a NASDAQ ITCH 5.0 file to the FPGA (SFP 1) and runs the simulated
 * exchange for the FPGA's OUCH 5.0 orders (SFP 2). Protocol: docs/protocol.md.
 * Build and run with ./run; program arguments go after "--", for example
 *   ./run -- --file ../../fpga/tb/data/20191230_QQQ.itch --speed 0 --trade
 *   ./run -- --ctl /tmp/itch-replay.sock          (service mode for the dashboard)
 * With no program arguments it prints the ports and exits.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <rte_common.h>
#include <rte_eal.h>

#include "dpdk_io.h"

/* Print command-line usage for the program arguments after EAL's "--". */
static void print_usage(const char *prog)
{
	printf("usage: %s [EAL args] -- [options]\n"
	       "  --file PATH          ITCH 5.0 file: raw NASDAQ .gz or filtered plain file\n"
	       "  --ticker SYM         stock to replay (default QQQ; must match the bitstream)\n"
	       "  --speed X            1 = real time (default), 0 = as fast as possible\n"
	       "  --trade              turn FPGA trading on after starting\n"
	       "  --open-at HH:MM[:SS] inject an opening cross then (files with none, e.g. BX)\n"
	       "  --start-at HH:MM[:SS] start mid-day: skip records before then except S and R\n"
	       "                       (missing book; opens trading 5 min later unless --open-at)\n"
	       "  --no-filter          send every stock, not only --ticker (FPGA pre-filters)\n"
	       "  --ctl PATH           service mode: dashboard control socket (no replay at start)\n"
	       "  --save-filtered PATH write the ticker-filtered records to PATH\n"
	       "  --max-pps N          at most N ITCH packets per second (0 = no cap; vfpga: 20000)\n"
	       "  --max-msgs N         ITCH messages per MoldUDP64 packet (1..64, default 64);\n"
	       "                       at most 12 of them S, R or the ticker's (FPGA limit)\n"
	       "  --drain-us N         gap between an injected message and its OUCH answer (20)\n"
	       "  --tail-ms N          keep answering after the last record (200)\n"
	       "  --port-itch N        DPDK port cabled to SFP 1 (0)\n"
	       "  --port-ouch N        DPDK port cabled to SFP 2 (1)\n"
	       "  --host-ip A.B.C.D    host address (192.168.10.1)\n"
	       "  --fpga-ip A.B.C.D    FPGA address (192.168.10.2)\n"
	       "  --fpga-mac MAC       FPGA MAC (02:00:00:4b:55:33)\n"
	       "  --no-exchange        do not answer the FPGA's orders\n"
	       "  --no-reset           do not reset the FPGA before the replay\n"
	       "  --events             print every event line\n", prog);
}

/* Parse an unsigned integer option value, exiting on invalid input. */
static uint32_t parse_u32(const char *flag, const char *val)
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

/* Parse a dotted IPv4 address, exiting on invalid input. */
static uint32_t parse_ip(const char *flag, const char *val)
{
	unsigned int a, b, c, d;
	char extra;

	if (val == NULL || sscanf(val, "%u.%u.%u.%u%c", &a, &b, &c, &d, &extra) != 4 ||
	    a > 255 || b > 255 || c > 255 || d > 255)
		rte_exit(EXIT_FAILURE, "invalid IPv4 address '%s' for %s\n", val ? val : "", flag);
	return (a << 24) | (b << 16) | (c << 8) | d;
}

/* Parse HH:MM[:SS] into nanoseconds after midnight, exiting on invalid input. */
static uint64_t parse_hhmm(const char *flag, const char *val)
{
	unsigned int h = 0, m = 0, s = 0;

	if (val == NULL || sscanf(val, "%u:%u:%u", &h, &m, &s) < 2 || h > 23 || m > 59 || s > 59)
		rte_exit(EXIT_FAILURE, "invalid time '%s' for %s (HH:MM or HH:MM:SS)\n",
			 val ? val : "", flag);
	return ((uint64_t)h * 3600U + m * 60U + s) * 1000000000ULL;
}

/* Parse a colon-separated MAC address, exiting on invalid input. */
static void parse_mac(const char *flag, const char *val, uint8_t out[6])
{
	unsigned int m[6];
	char extra;
	int i;

	if (val == NULL || sscanf(val, "%x:%x:%x:%x:%x:%x%c", &m[0], &m[1], &m[2], &m[3], &m[4],
				  &m[5], &extra) != 6)
		rte_exit(EXIT_FAILURE, "invalid MAC '%s' for %s\n", val ? val : "", flag);
	for (i = 0; i < 6; i++)
		out[i] = (uint8_t)m[i];
}

/* Apply a flag without a value; returns 0 if matched, -1 otherwise. */
static int apply_flag(const char *arg, struct dpdk_app_cfg *cfg)
{
	if (strcmp(arg, "--trade") == 0)
		cfg->trade = true;
	else if (strcmp(arg, "--no-exchange") == 0)
		cfg->rc.exchange_on = false;
	else if (strcmp(arg, "--no-reset") == 0)
		cfg->rc.reset_on_start = false;
	else if (strcmp(arg, "--events") == 0)
		cfg->print_events = true;
	else if (strcmp(arg, "--no-filter") == 0)
		cfg->rc.whole_market = true;
	else
		return -1;
	return 0;
}

/* Apply an option whose value is a string or address; returns 1 if matched, -1 otherwise. */
static int apply_str_option(const char *arg, const char *next, struct dpdk_app_cfg *cfg)
{
	if (next == NULL)
		return -1;
	if (strcmp(arg, "--file") == 0 || strcmp(arg, "--itch-file") == 0)
		cfg->itch_file = next;
	else if (strcmp(arg, "--ticker") == 0)
		snprintf(cfg->rc.ticker, sizeof(cfg->rc.ticker), "%s", next);
	else if (strcmp(arg, "--ctl") == 0)
		cfg->ctl_path = next;
	else if (strcmp(arg, "--save-filtered") == 0)
		cfg->save_filtered = next;
	else if (strcmp(arg, "--open-at") == 0)
		cfg->rc.open_ts = parse_hhmm(arg, next);
	else if (strcmp(arg, "--start-at") == 0)
		cfg->rc.start_ts = parse_hhmm(arg, next);
	else if (strcmp(arg, "--speed") == 0)
		cfg->rc.speed = strtod(next, NULL);
	else if (strcmp(arg, "--host-ip") == 0)
		cfg->rc.host_itch.ip = cfg->rc.host_ouch.ip = parse_ip(arg, next);
	else if (strcmp(arg, "--fpga-ip") == 0)
		cfg->rc.fpga.ip = parse_ip(arg, next);
	else if (strcmp(arg, "--fpga-mac") == 0)
		parse_mac(arg, next, cfg->rc.fpga.mac);
	else
		return -1;
	return 1;
}

/* Apply an integer option; returns 1 if matched, -1 otherwise. */
static int apply_u32_option(const char *arg, const char *next, struct dpdk_app_cfg *cfg)
{
	if (strcmp(arg, "--max-msgs") == 0) {
		uint32_t m = parse_u32(arg, next);

		cfg->rc.max_msgs = (m == 0 || m > 64U) ? 64U : (uint16_t)m;
	} else if (strcmp(arg, "--max-pps") == 0) {
		cfg->rc.max_pps = parse_u32(arg, next);
	} else if (strcmp(arg, "--drain-us") == 0) {
		cfg->rc.drain_ns = (uint64_t)parse_u32(arg, next) * 1000ULL;
	} else if (strcmp(arg, "--tail-ms") == 0) {
		cfg->tail_ms = parse_u32(arg, next);
	} else if (strcmp(arg, "--port-itch") == 0 || strcmp(arg, "--port-tx") == 0) {
		cfg->port_itch = (uint16_t)parse_u32(arg, next);
	} else if (strcmp(arg, "--port-ouch") == 0) {
		cfg->port_ouch = (uint16_t)parse_u32(arg, next);
	} else {
		return -1;
	}
	return 1;
}

/* Parse the program arguments (after EAL's) into cfg. */
static void parse_app_args(int argc, char **argv, struct dpdk_app_cfg *cfg)
{
	int i;

	dpdk_default_app_cfg(cfg);
	for (i = 1; i < argc; i++) {
		const char *arg = argv[i];
		const char *next = (i + 1 < argc) ? argv[i + 1] : NULL;
		int used;

		if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
			print_usage(argv[0]);
			exit(0);
		}
		if (apply_flag(arg, cfg) == 0)
			continue;
		used = apply_str_option(arg, next, cfg);
		if (used < 0)
			used = apply_u32_option(arg, next, cfg);
		if (used < 0)
			rte_exit(EXIT_FAILURE, "unknown option or missing value: '%s' (see --help)\n", arg);
		i += used;
	}
}

/* Start DPDK, print the ports, and run a replay or the dashboard service if asked. */
int main(int argc, char **argv)
{
	struct dpdk_app_cfg cfg;
	int rc = 0;
	int consumed = rte_eal_init(argc, argv);

	if (consumed < 0)
		rte_exit(EXIT_FAILURE, "EAL init failed\n");
	parse_app_args(argc - consumed, argv + consumed, &cfg);
	dpdk_print_all_ports();
	if ((cfg.itch_file != NULL || cfg.ctl_path != NULL) && dpdk_run(&cfg) != 0)
		rc = EXIT_FAILURE;
	if (rte_eal_cleanup() != 0)
		rte_exit(EXIT_FAILURE, "EAL cleanup failed\n");
	return rc;
}
