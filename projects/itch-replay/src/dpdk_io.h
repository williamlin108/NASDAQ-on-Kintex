/*
 * DPDK side of itch-replay: opens the two NIC ports, gives the replay engine (replay.h)
 * its frame I/O and clock, and runs either one replay from the command line or a
 * long-running service driven by the dashboard over the control socket.
 */
#ifndef DPDK_IO_H
#define DPDK_IO_H

#include <stdbool.h>
#include <stdint.h>

#include "replay.h"

/* Program settings (command line, see main.c). */
struct dpdk_app_cfg {
	struct replay_cfg rc;
	uint16_t port_itch;		/* DPDK port cabled to FPGA SFP 1 */
	uint16_t port_ouch;		/* DPDK port cabled to FPGA SFP 2 */
	const char *itch_file;
	const char *save_filtered;
	const char *ctl_path;		/* set: service mode for the dashboard */
	bool trade;			/* send TRADE on after starting */
	bool print_events;		/* print every event line (command-line mode) */
	uint32_t tail_ms;		/* keep answering this long after the last record */
};

/* Fill cfg with the defaults. */
void dpdk_default_app_cfg(struct dpdk_app_cfg *cfg);

/* Print one summary line for every DPDK port opened by EAL. */
void dpdk_print_all_ports(void);

/* Run the replay (command-line mode) or the dashboard service; returns 0 or -1. */
int dpdk_run(const struct dpdk_app_cfg *cfg);

#endif /* DPDK_IO_H */
