/*
 * DPDK port initialization, timestamp-paced MoldUDP64 ITCH 5.0 TX streamer,
 * and Port 1 SoupBinTCP/OUCH 4.2 virtual exchange poll loop with TSC latency.
 */
#ifndef DPDK_IO_H
#define DPDK_IO_H

#include <stdbool.h>
#include <stdint.h>

#include "itch_proto.h"

struct dpdk_replay_cfg {
	const char *itch_file;
	const char *ticker;
	uint16_t locate;
	uint16_t port_itch_tx;
	uint16_t port_ouch_io;
	uint16_t udp_dst_port;
	uint16_t ouch_host_port;
	uint16_t max_msgs_per_pkt;
	uint32_t drain_ms;
	bool paced;
	bool active_syn;
	double speed_mult;
};

/* Populate default replay and virtual-exchange runtime parameters. */
void dpdk_default_replay_cfg(struct dpdk_replay_cfg *cfg);

/* Print one summary line for every DPDK port opened by EAL. */
void dpdk_print_all_ports(void);

/* Run the Port 0 MoldUDP64 streamer + Port 1 OUCH virtual exchange benchmark. */
int dpdk_run_replay_benchmark(const struct dpdk_replay_cfg *cfg);

#endif /* DPDK_IO_H */
