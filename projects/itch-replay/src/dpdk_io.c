/*
 * DPDK side of itch-replay: port setup, frame I/O and TSC clock for the replay engine,
 * and the two run modes (one replay from the command line, or the dashboard service).
 */
#include "dpdk_io.h"
#include "ctl.h"

#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <rte_cycles.h>
#include <rte_eal.h>
#include <rte_ethdev.h>
#include <rte_lcore.h>
#include <rte_mbuf.h>
#include <rte_mempool.h>

#define DPDK_MBUF_COUNT		8191U
#define DPDK_MBUF_CACHE		250U
#define DPDK_RING_DESC		1024U
#define DPDK_RX_BURST		32U
#define DPDK_TX_RETRY_MAX	256U
#define CTL_POLL_EVERY		256U

/* The NIC side of the replay engine. */
struct dpdk_rt {
	struct rte_mempool *pool;
	uint16_t port_itch;
	uint16_t port_ouch;
	uint64_t tsc_hz;
	uint64_t tsc0;
};

static volatile sig_atomic_t quit_flag;

/* Ask the main loop to stop (SIGINT, SIGTERM). */
static void on_signal(int sig)
{
	(void)sig;
	quit_flag = 1;
}

/* Fill cfg with the defaults. */
void dpdk_default_app_cfg(struct dpdk_app_cfg *cfg)
{
	memset(cfg, 0, sizeof(*cfg));
	replay_default_cfg(&cfg->rc);
	cfg->port_itch = 0;
	cfg->port_ouch = 1;
	cfg->tail_ms = 200;
}

/* Print one line with a port's driver, MAC address, link state and TX queue count. */
static void print_port_summary(uint16_t port)
{
	struct rte_eth_dev_info info;
	struct rte_ether_addr mac;
	struct rte_eth_link link;

	if (rte_eth_dev_info_get(port, &info) != 0 ||
	    rte_eth_macaddr_get(port, &mac) != 0 ||
	    rte_eth_link_get_nowait(port, &link) < 0) {
		printf("port %u: could not read port details\n", port);
		return;
	}
	printf("port %u: %s " RTE_ETHER_ADDR_PRT_FMT " link %s, max %u txq\n",
	       port, info.driver_name, RTE_ETHER_ADDR_BYTES(&mac),
	       link.link_status ? "up" : "down", info.max_tx_queues);
}

/* Print one summary line for every DPDK port opened by EAL. */
void dpdk_print_all_ports(void)
{
	uint16_t port;

	RTE_ETH_FOREACH_DEV(port)
		print_port_summary(port);
}

/* Configure, set up queues for and start one port with 1 RX and 1 TX queue. */
static void init_port(uint16_t port, struct rte_mempool *pool)
{
	struct rte_eth_conf conf;
	uint16_t nb_rxd = DPDK_RING_DESC, nb_txd = DPDK_RING_DESC;
	unsigned int sock;
	int rc;

	if (!rte_eth_dev_is_valid_port(port))
		rte_exit(EXIT_FAILURE, "port %u is not available (check -a / --vdev in eal.conf)\n", port);
	memset(&conf, 0, sizeof(conf));
	rc = rte_eth_dev_configure(port, 1, 1, &conf);
	if (rc != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_configure(port %u) failed: %d\n", port, rc);
	rc = rte_eth_dev_adjust_nb_rx_tx_desc(port, &nb_rxd, &nb_txd);
	if (rc != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_adjust_nb_rx_tx_desc(port %u) failed: %d\n", port, rc);
	sock = (unsigned int)rte_eth_dev_socket_id(port);
	rc = rte_eth_rx_queue_setup(port, 0, nb_rxd, sock, NULL, pool);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_rx_queue_setup(port %u) failed: %d\n", port, rc);
	rc = rte_eth_tx_queue_setup(port, 0, nb_txd, sock, NULL);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_tx_queue_setup(port %u) failed: %d\n", port, rc);
	rc = rte_eth_dev_start(port);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_start(port %u) failed: %d\n", port, rc);
	/* the FPGA's MAC is fixed, but promiscuous mode also shows stray frames in rx_other */
	rc = rte_eth_promiscuous_enable(port);
	if (rc != 0 && rc != -ENOTSUP)
		rte_exit(EXIT_FAILURE, "rte_eth_promiscuous_enable(port %u) failed: %d\n", port, rc);
}

/* Stop a started port, logging a driver error. */
static void stop_port(uint16_t port)
{
	int rc = rte_eth_dev_stop(port);

	if (rc != 0)
		fprintf(stderr, "warning: rte_eth_dev_stop(port %u) returned %d\n", port, rc);
}

/* Create the mbuf pool, start both ports and copy their MACs into the replay settings. */
static void setup_ports(const struct dpdk_app_cfg *cfg, struct dpdk_rt *rt, struct replay_cfg *rc)
{
	struct rte_ether_addr mac;

	memset(rt, 0, sizeof(*rt));
	rt->port_itch = cfg->port_itch;
	rt->port_ouch = cfg->port_ouch;
	rt->tsc_hz = rte_get_tsc_hz();
	if (rt->tsc_hz == 0)
		rte_exit(EXIT_FAILURE, "rte_get_tsc_hz returned 0\n");
	rt->tsc0 = rte_rdtsc();
	rt->pool = rte_pktmbuf_pool_create("replay_pool", DPDK_MBUF_COUNT, DPDK_MBUF_CACHE, 0,
					   RTE_MBUF_DEFAULT_BUF_SIZE, (int)rte_socket_id());
	if (rt->pool == NULL)
		rte_exit(EXIT_FAILURE, "rte_pktmbuf_pool_create failed: %s\n", rte_strerror(rte_errno));
	init_port(rt->port_itch, rt->pool);
	if (rt->port_ouch != rt->port_itch)
		init_port(rt->port_ouch, rt->pool);
	if (rte_eth_macaddr_get(rt->port_itch, &mac) != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_macaddr_get(port %u) failed\n", rt->port_itch);
	memcpy(rc->host_itch.mac, mac.addr_bytes, 6);
	if (rte_eth_macaddr_get(rt->port_ouch, &mac) != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_macaddr_get(port %u) failed\n", rt->port_ouch);
	memcpy(rc->host_ouch.mac, mac.addr_bytes, 6);
}

/* Send one frame on a replay port (copied into an mbuf); returns 0 or -1. */
static int io_tx(void *ctx, int port, const uint8_t *frame, uint16_t len)
{
	struct dpdk_rt *rt = ctx;
	uint16_t pid = port == REPLAY_PORT_ITCH ? rt->port_itch : rt->port_ouch;
	struct rte_mbuf *m = rte_pktmbuf_alloc(rt->pool);
	uint8_t *dst;
	uint32_t tries;

	if (m == NULL)
		return -1;
	dst = (uint8_t *)rte_pktmbuf_append(m, len);
	if (dst == NULL) {
		rte_pktmbuf_free(m);
		return -1;
	}
	memcpy(dst, frame, len);
	/* a full TX ring drains in microseconds, so retry briefly before dropping */
	for (tries = 0; tries < DPDK_TX_RETRY_MAX; tries++)
		if (rte_eth_tx_burst(pid, 0, &m, 1) == 1)
			return 0;
	rte_pktmbuf_free(m);
	return -1;
}

/* Receive one burst from the OUCH port and hand each frame to the engine. */
static void io_rx(void *ctx, replay_frame_fn on_frame, void *arg)
{
	struct dpdk_rt *rt = ctx;
	struct rte_mbuf *pkts[DPDK_RX_BURST];
	uint16_t n = rte_eth_rx_burst(rt->port_ouch, 0, pkts, DPDK_RX_BURST);
	uint16_t i;

	for (i = 0; i < n; i++) {
		struct rte_mbuf *m = pkts[i];

		/* frames from this link are small; a chained mbuf is not ours */
		if (m->nb_segs == 1)
			on_frame(arg, rte_pktmbuf_mtod(m, const uint8_t *), rte_pktmbuf_data_len(m));
		rte_pktmbuf_free(m);
	}
}

/* Nanoseconds since the ports were set up, from the TSC. */
static uint64_t io_now_ns(void *ctx)
{
	const struct dpdk_rt *rt = ctx;
	uint64_t d = rte_rdtsc() - rt->tsc0;

	return (d / rt->tsc_hz) * 1000000000ULL + ((d % rt->tsc_hz) * 1000000000ULL) / rt->tsc_hz;
}

/* Print event lines whose type is worth showing on the terminal (or all of them). */
static void print_event(void *ctx, const char *line)
{
	const struct dpdk_app_cfg *cfg = ctx;

	if (cfg->print_events || strstr(line, "\"ev\":\"ouch\"") || strstr(line, "\"ok\":false") ||
	    strstr(line, "\"ev\":\"loaded\"") || strstr(line, "\"ev\":\"state\""))
		printf("%s\n", line);
}

/* Print the end-of-run summary. */
static void print_summary(const struct replay *r)
{
	const struct replay_counters *c = &r->c;
	const struct ex_stats *s = &r->ex.st;

	printf("\n=== itch-replay summary ===\n");
	printf("ITCH:      %" PRIu64 " records in %" PRIu64 " MoldUDP64 packets, %" PRIu64
	       " injected by the exchange, %" PRIu64 " TX failures\n",
	       c->itch_msgs, c->itch_pkts, c->injected, c->tx_fail);
	printf("OUCH:      %" PRIu64 " from FPGA, %" PRIu64 " to FPGA | enters %" PRIu64
	       " cancels %" PRIu64 " (ignored %" PRIu64 ") fills %" PRIu64 " (%" PRIu64 " sh)\n",
	       c->ouch_rx, c->ouch_tx, s->enters, s->cancels, s->cancels_ignored, s->fills,
	       s->filled_shares);
	printf("Position:  %" PRId64 " sh, cash %+.4f $\n", s->position, (double)s->cash_px4 / 1e4);
	printf("Telemetry: %" PRIu64 " frames; other frames on SFP 2: %" PRIu64 "\n",
	       c->telem_rx, c->rx_other);
	if (c->lat_samples)
		printf("Latency:   last ITCH packet -> OUCH: n=%" PRIu64 " min %" PRIu64 " avg %" PRIu64
		       " max %" PRIu64 " ns\n", c->lat_samples, c->lat_min_ns,
		       c->lat_sum_ns / c->lat_samples, c->lat_max_ns);
	else
		printf("Latency:   no OUCH orders received\n");
}

/* Load the file, save the filtered copy if asked, start, and stream until done or Ctrl+C. */
static int run_once(const struct dpdk_app_cfg *cfg, struct replay *r)
{
	uint64_t end;

	if (replay_load(r, cfg->itch_file, cfg->rc.ticker) != 0)
		return -1;
	if (cfg->save_filtered && itch_save(&r->buf, cfg->save_filtered) != 0)
		fprintf(stderr, "warning: could not write %s\n", cfg->save_filtered);
	if (replay_start(r) != 0)
		return -1;
	if (cfg->trade)
		replay_ctrl(r, CTRL_TRADE, 1);
	while (!quit_flag && r->state == RP_RUNNING)
		replay_poll(r);
	/* keep answering the FPGA for a moment after the last record */
	end = r->io.now_ns(r->io.ctx) + (uint64_t)cfg->tail_ms * 1000000ULL;
	while (!quit_flag && r->io.now_ns(r->io.ctx) < end)
		replay_poll(r);
	print_summary(r);
	return 0;
}

/* Pass one control-socket command line to the engine. */
static void on_ctl_line(void *ctx, const char *line)
{
	(void)replay_command(ctx, line);
}

/* Send one event line to the control-socket clients. */
static void ctl_emit(void *ctx, const char *line)
{
	ctl_send(ctx, line);
}

/* Serve the dashboard over the control socket until Ctrl+C. */
static int run_service(const struct dpdk_app_cfg *cfg, struct replay *r, struct ctl *c)
{
	uint32_t n = 0;

	printf("control socket %s ready; Ctrl+C to stop\n", cfg->ctl_path);
	fflush(stdout);
	if (cfg->itch_file != NULL)
		(void)replay_load(r, cfg->itch_file, cfg->rc.ticker);
	while (!quit_flag) {
		replay_poll(r);
		if (++n % CTL_POLL_EVERY == 0)
			ctl_poll(c, on_ctl_line, r);
	}
	return 0;
}

/* Run the replay (command-line mode) or the dashboard service; returns 0 or -1. */
int dpdk_run(const struct dpdk_app_cfg *cfg)
{
	struct replay_cfg rc = cfg->rc;
	struct replay_io io;
	struct dpdk_rt rt;
	struct replay *r = malloc(sizeof(*r));
	struct ctl c;
	int ret;

	if (r == NULL)
		rte_exit(EXIT_FAILURE, "out of memory\n");
	setup_ports(cfg, &rt, &rc);
	io.ctx = &rt;
	io.tx = io_tx;
	io.rx = io_rx;
	io.now_ns = io_now_ns;
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	if (cfg->ctl_path != NULL && ctl_open(&c, cfg->ctl_path) != 0)
		rte_exit(EXIT_FAILURE, "cannot create control socket %s: %s\n", cfg->ctl_path,
			 strerror(errno));
	if (replay_init(r, &rc, &io, cfg->ctl_path ? ctl_emit : print_event,
			cfg->ctl_path ? (void *)&c : (void *)cfg) != 0)
		rte_exit(EXIT_FAILURE, "replay_init: out of memory\n");
	ret = cfg->ctl_path ? run_service(cfg, r, &c) : run_once(cfg, r);
	if (cfg->ctl_path != NULL)
		ctl_close(&c);
	replay_free(r);
	free(r);
	if (rt.port_ouch != rt.port_itch)
		stop_port(rt.port_ouch);
	stop_port(rt.port_itch);
	rte_mempool_free(rt.pool);
	return ret;
}
