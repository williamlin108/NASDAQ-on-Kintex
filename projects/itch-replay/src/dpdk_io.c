/*
 * DPDK I/O backend for itch-replay: configures mlx5 ports, paces MoldUDP64 ITCH
 * frames out of Port 0, services ARP/TCP/SoupBinTCP/OUCH on Port 1, and measures
 * hardware tick-to-trade latency with rte_rdtsc().
 */
#include "dpdk_io.h"

#include <errno.h>
#include <inttypes.h>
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

struct dpdk_runtime {
	struct rte_mempool *pool;
	uint16_t port_tx;
	uint16_t port_ouch;
	uint64_t tsc_hz;
	uint64_t tx_pkts;
	uint64_t tx_drops;
	uint64_t rx_ouch_pkts;
	uint64_t tx_ouch_pkts;
};

/* Populate default replay and virtual-exchange runtime parameters. */
void dpdk_default_replay_cfg(struct dpdk_replay_cfg *cfg)
{
	memset(cfg, 0, sizeof(*cfg));
	cfg->ticker = "AAPL";
	cfg->locate = 0;
	cfg->port_itch_tx = 0;
	cfg->port_ouch_io = 1;
	cfg->udp_dst_port = ITCH_DEFAULT_UDP_DST_PORT;
	cfg->ouch_host_port = ITCH_DEFAULT_OUCH_HOST_PORT;
	cfg->max_msgs_per_pkt = 1U;
	cfg->drain_ms = 50U;
	cfg->paced = false;
	cfg->active_syn = false;
	cfg->speed_mult = 1.0;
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

/* Convert a TSC cycle delta to nanoseconds without 64-bit integer overflow. */
static uint64_t tsc_delta_to_ns(uint64_t delta_cycles, uint64_t tsc_hz)
{
	uint64_t sec, rem;

	if (tsc_hz == 0)
		return 0;
	sec = delta_cycles / tsc_hz;
	rem = delta_cycles % tsc_hz;
	return sec * 1000000000ULL + (rem * 1000000000ULL) / tsc_hz;
}

/* Configure, queue-setup, and start one DPDK Ethernet port with 1 RXQ and 1 TXQ. */
static void init_dpdk_port(uint16_t port, struct rte_mempool *pool)
{
	struct rte_eth_conf port_conf;
	struct rte_eth_dev_info dev_info;
	uint16_t nb_rxd = DPDK_RING_DESC;
	uint16_t nb_txd = DPDK_RING_DESC;
	unsigned int sock_id;
	int rc;

	if (!rte_eth_dev_is_valid_port(port))
		rte_exit(EXIT_FAILURE, "port %u is not available in EAL\n", port);
	rc = rte_eth_dev_info_get(port, &dev_info);
	if (rc != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_info_get(port %u) failed: %d\n", port, rc);

	memset(&port_conf, 0, sizeof(port_conf));
	rc = rte_eth_dev_configure(port, 1, 1, &port_conf);
	if (rc != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_configure(port %u) failed: %d\n", port, rc);
	rc = rte_eth_dev_adjust_nb_rx_tx_desc(port, &nb_rxd, &nb_txd);
	if (rc != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_adjust_nb_rx_tx_desc(port %u) failed: %d\n",
			 port, rc);

	sock_id = (unsigned int)rte_eth_dev_socket_id(port);
	rc = rte_eth_rx_queue_setup(port, 0, nb_rxd, sock_id, NULL, pool);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_rx_queue_setup(port %u) failed: %d\n", port, rc);
	rc = rte_eth_tx_queue_setup(port, 0, nb_txd, sock_id, NULL);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_tx_queue_setup(port %u) failed: %d\n", port, rc);
	rc = rte_eth_dev_start(port);
	if (rc < 0)
		rte_exit(EXIT_FAILURE, "rte_eth_dev_start(port %u) failed: %d\n", port, rc);
	rc = rte_eth_promiscuous_enable(port);
	if (rc != 0 && rc != -ENOTSUP)
		rte_exit(EXIT_FAILURE, "rte_eth_promiscuous_enable(port %u) failed: %d\n",
			 port, rc);
}

/* Stop a started DPDK port and log any driver error. */
static void stop_dpdk_port(uint16_t port)
{
	int rc = rte_eth_dev_stop(port);

	if (rc != 0)
		fprintf(stderr, "warning: rte_eth_dev_stop(port %u) returned %d\n", port, rc);
}

/* Allocate the shared packet mbuf pool and initialize Port 0 and Port 1. */
static void setup_dpdk_runtime(const struct dpdk_replay_cfg *cfg, struct dpdk_runtime *rt,
			       struct itch_net_cfg *net_cfg)
{
	struct rte_ether_addr mac0, mac1;

	memset(rt, 0, sizeof(*rt));
	rt->port_tx = cfg->port_itch_tx;
	rt->port_ouch = cfg->port_ouch_io;
	rt->tsc_hz = rte_get_tsc_hz();
	if (rt->tsc_hz == 0)
		rte_exit(EXIT_FAILURE, "rte_get_tsc_hz returned 0\n");

	rt->pool = rte_pktmbuf_pool_create("itch_mbuf_pool", DPDK_MBUF_COUNT,
					   DPDK_MBUF_CACHE, 0,
					   RTE_MBUF_DEFAULT_BUF_SIZE,
					   (int)rte_socket_id());
	if (rt->pool == NULL)
		rte_exit(EXIT_FAILURE, "rte_pktmbuf_pool_create failed: %s\n",
			 rte_strerror(rte_errno));

	init_dpdk_port(rt->port_tx, rt->pool);
	if (rt->port_ouch != rt->port_tx)
		init_dpdk_port(rt->port_ouch, rt->pool);

	if (rte_eth_macaddr_get(rt->port_tx, &mac0) != 0 ||
	    rte_eth_macaddr_get(rt->port_ouch, &mac1) != 0)
		rte_exit(EXIT_FAILURE, "rte_eth_macaddr_get failed\n");
	memcpy(net_cfg->port0_src_mac, mac0.addr_bytes, 6);
	memcpy(net_cfg->port1_host_mac, mac1.addr_bytes, 6);
}

/* Copy a wire frame into an mbuf and transmit it on the requested DPDK port. */
static int tx_wire_pkt(struct dpdk_runtime *rt, uint16_t port, const struct itch_pkt_buf *pkt)
{
	struct rte_mbuf *m;
	uint8_t *dst;
	uint32_t tries;

	m = rte_pktmbuf_alloc(rt->pool);
	if (m == NULL) {
		rt->tx_drops++;
		return -1;
	}
	dst = (uint8_t *)rte_pktmbuf_append(m, pkt->len);
	if (dst == NULL) {
		rte_pktmbuf_free(m);
		rt->tx_drops++;
		return -1;
	}
	memcpy(dst, pkt->data, pkt->len);
	for (tries = 0; tries < DPDK_TX_RETRY_MAX; tries++) {
		if (rte_eth_tx_burst(port, 0, &m, 1) == 1)
			return 0;
	}
	rte_pktmbuf_free(m);
	rt->tx_drops++;
	return -1;
}

/* Transmit an array of outbound OUCH/TCP/ARP frames on Port 1. */
static void tx_ouch_batch(struct dpdk_runtime *rt, const struct itch_pkt_buf *pkts, size_t cnt)
{
	size_t i;

	for (i = 0; i < cnt; i++) {
		if (tx_wire_pkt(rt, rt->port_ouch, &pkts[i]) == 0)
			rt->tx_ouch_pkts++;
	}
}

/* Poll Port 1 RX burst, feed frames to virtual exchange, and record TSC latency. */
static void poll_ouch_port(struct dpdk_runtime *rt, struct itch_exchange *ex,
			   uint64_t *last_itch_tx_tsc)
{
	struct rte_mbuf *rx_pkts[DPDK_RX_BURST];
	struct itch_pkt_buf out_pkts[ITCH_MAX_OUT_PKTS];
	uint16_t nb_rx = rte_eth_rx_burst(rt->port_ouch, 0, rx_pkts, DPDK_RX_BURST);
	uint64_t rx_tsc;
	uint16_t i;

	if (nb_rx == 0)
		return;
	rx_tsc = rte_rdtsc();
	rt->rx_ouch_pkts += nb_rx;
	for (i = 0; i < nb_rx; i++) {
		const uint8_t *raw = rte_pktmbuf_mtod(rx_pkts[i], const uint8_t *);
		size_t raw_len = rte_pktmbuf_pkt_len(rx_pkts[i]);
		uint64_t before_ops = ex->stats.orders_entered +
				      ex->stats.orders_canceled +
				      ex->stats.orders_replaced;
		size_t n_out = itch_exchange_rx_frame(ex, raw, raw_len,
						      out_pkts, ITCH_MAX_OUT_PKTS);
		uint64_t after_ops = ex->stats.orders_entered +
				     ex->stats.orders_canceled +
				     ex->stats.orders_replaced;

		if (after_ops > before_ops && *last_itch_tx_tsc != 0 &&
		    rx_tsc >= *last_itch_tx_tsc) {
			uint64_t ns = tsc_delta_to_ns(rx_tsc - *last_itch_tx_tsc, rt->tsc_hz);

			itch_exchange_record_latency(ex, ns);
			*last_itch_tx_tsc = 0;
		}
		tx_ouch_batch(rt, out_pkts, n_out);
		rte_pktmbuf_free(rx_pkts[i]);
	}
}

/* Wait until target TSC while continuously servicing Port 1 OUCH RX/TX. */
static void pace_until_tsc(struct dpdk_runtime *rt, struct itch_exchange *ex,
			   uint64_t target_tsc, uint64_t *last_itch_tx_tsc)
{
	while (rte_rdtsc() < target_tsc)
		poll_ouch_port(rt, ex, last_itch_tx_tsc);
}

/* Optionally initiate ARP + active TCP SYN on Port 1 before ITCH replay begins. */
static void initiate_active_session(struct dpdk_runtime *rt, struct itch_exchange *ex,
				    uint64_t *last_tx_tsc)
{
	struct itch_pkt_buf pkt;
	uint64_t deadline = rte_rdtsc() + rt->tsc_hz / 50ULL;

	itch_build_arp_request(ex, &pkt);
	if (tx_wire_pkt(rt, rt->port_ouch, &pkt) == 0)
		rt->tx_ouch_pkts++;
	pace_until_tsc(rt, ex, rte_rdtsc() + rt->tsc_hz / 200ULL, last_tx_tsc);

	itch_build_tcp_syn(ex, &pkt);
	if (tx_wire_pkt(rt, rt->port_ouch, &pkt) == 0)
		rt->tx_ouch_pkts++;
	while (!ex->tcp_established && rte_rdtsc() < deadline)
		poll_ouch_port(rt, ex, last_tx_tsc);
}

/* Stream the entire ITCH dataset out of Port 0 while polling OUCH on Port 1. */
static void stream_itch_loop(const struct dpdk_replay_cfg *cfg, struct dpdk_runtime *rt,
			     struct itch_exchange *ex, struct itch_dataset *ds)
{
	struct itch_pkt_buf mold_pkt;
	struct itch_pkt_buf ouch_pkts[ITCH_MAX_OUT_PKTS];
	uint64_t base_itch_ns = 0, base_tsc = 0, last_tx_tsc = 0;
	bool have_base = false;
	double rate = (cfg->speed_mult > 0.0) ? cfg->speed_mult : 1.0;

	if (cfg->active_syn)
		initiate_active_session(rt, ex, &last_tx_tsc);
	while (true) {
		size_t ouch_cnt = 0;
		uint64_t pkt_ts_ns = 0;
		size_t packed = itch_pack_next_moldudp64(
			ex, ds, ITCH_DEFAULT_MOLD_MAX_PAYLOAD, cfg->max_msgs_per_pkt,
			&mold_pkt, ouch_pkts, &ouch_cnt, ITCH_MAX_OUT_PKTS, &pkt_ts_ns);

		if (packed == 0)
			break;
		if (cfg->paced && pkt_ts_ns > 0) {
			if (!have_base) {
				base_itch_ns = pkt_ts_ns;
				base_tsc = rte_rdtsc();
				have_base = true;
			} else if (pkt_ts_ns > base_itch_ns) {
				double scaled_ns = (double)(pkt_ts_ns - base_itch_ns) / rate;
				uint64_t off_tsc = (uint64_t)((scaled_ns * (double)rt->tsc_hz) /
							      1e9);
				pace_until_tsc(rt, ex, base_tsc + off_tsc, &last_tx_tsc);
			}
		}
		if (tx_wire_pkt(rt, rt->port_tx, &mold_pkt) == 0) {
			last_tx_tsc = rte_rdtsc();
			rt->tx_pkts++;
		}
		tx_ouch_batch(rt, ouch_pkts, ouch_cnt);
		poll_ouch_port(rt, ex, &last_tx_tsc);
	}
	pace_until_tsc(rt, ex, rte_rdtsc() + (rt->tsc_hz * cfg->drain_ms) / 1000ULL,
		       &last_tx_tsc);
}

/* Print the benchmark summary of MoldUDP64 TX, OUCH fills, Win/Scratch/Loss, and latency. */
static void print_benchmark_summary(const struct dpdk_runtime *rt,
				    const struct itch_exchange *ex,
				    const struct itch_dataset *ds)
{
	const struct itch_pnl_stats *st = &ex->stats;
	const struct itch_latency_stats *lat = &ex->latency;
	double pnl_usd = (double)st->realized_pnl_px4 / 10000.0;
	uint64_t avg_ns = (lat->samples > 0) ? (lat->sum_ns / lat->samples) : 0;

	printf("\n=== ITCH 5.0 + OUCH 4.2 Virtual Exchange Summary ===\n");
	printf("ITCH records:  %" PRIu64 " msgs in %" PRIu64 " MoldUDP64 pkts (drops: %" PRIu64 ")\n",
	       ds->record_count, rt->tx_pkts, rt->tx_drops);
	printf("OUCH traffic:  %" PRIu64 " RX / %" PRIu64 " TX frames | entered=%" PRIu64
	       " canceled=%" PRIu64 " replaced=%" PRIu64 " fills=%" PRIu64 " (%" PRIu64 " sh)\n",
	       rt->rx_ouch_pkts, rt->tx_ouch_pkts, st->orders_entered, st->orders_canceled,
	       st->orders_replaced, st->fills, st->filled_shares);
	printf("Round-trips:   wins=%" PRIu64 " scratches=%" PRIu64 " losses=%" PRIu64
	       " | open_pos=%d sh | realized_pnl=$%.2f\n",
	       st->wins, st->scratches, st->losses, st->position_shares, pnl_usd);
	if (lat->samples > 0) {
		printf("Tick-to-trade: samples=%" PRIu64 " min=%" PRIu64 " ns avg=%" PRIu64
		       " ns max=%" PRIu64 " ns\n",
		       lat->samples, lat->min_ns, avg_ns, lat->max_ns);
	} else {
		printf("Tick-to-trade: 0 OUCH responses observed\n");
	}
}

/* Run the Port 0 MoldUDP64 streamer + Port 1 OUCH virtual exchange benchmark. */
int dpdk_run_replay_benchmark(const struct dpdk_replay_cfg *cfg)
{
	struct itch_dataset ds;
	struct itch_net_cfg net_cfg;
	struct itch_exchange *ex;
	struct dpdk_runtime rt;

	if (itch_dataset_load(&ds, cfg->itch_file) != 0) {
		fprintf(stderr, "error: failed to load ITCH dataset '%s'\n", cfg->itch_file);
		return -1;
	}
	itch_default_net_cfg(&net_cfg);
	net_cfg.moldudp_dst_port = cfg->udp_dst_port;
	net_cfg.ouch_host_port = cfg->ouch_host_port;

	setup_dpdk_runtime(cfg, &rt, &net_cfg);
	ex = itch_exchange_create(&net_cfg);
	if (ex == NULL)
		rte_exit(EXIT_FAILURE, "itch_exchange_create out of memory\n");
	itch_exchange_set_target(ex, cfg->ticker, cfg->locate);

	stream_itch_loop(cfg, &rt, ex, &ds);
	print_benchmark_summary(&rt, ex, &ds);

	if (rt.port_ouch != rt.port_tx)
		stop_dpdk_port(rt.port_ouch);
	stop_dpdk_port(rt.port_tx);
	rte_mempool_free(rt.pool);
	itch_exchange_destroy(ex);
	itch_dataset_unload(&ds);
	return 0;
}
