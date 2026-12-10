/*
 * Unit and end-to-end closed-loop test suite for itch_proto.c: verifies RFC 1071
 * checksums, MoldUDP64 packing, ARP/TCP/SoupBinTCP framing, OUCH 4.2 wire layout,
 * FIFO queue matching, and Win/Scratch/Loss PnL accounting against dummy.itch.
 */
#include "../src/itch_proto.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ASSERT_TRUE(cond, msg) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg)); \
		exit(EXIT_FAILURE); \
	} \
} while (0)

struct fpga_sim_peer {
	uint8_t mac[6];
	uint32_t ip;
	uint16_t port;
	uint32_t seq;
	uint32_t ack;
	uint32_t next_token;
};

/* Write a 16-bit big-endian integer into buf. */
static void put_be16(uint8_t *buf, uint16_t v)
{
	buf[0] = (uint8_t)(v >> 8);
	buf[1] = (uint8_t)(v & 0xFFU);
}

/* Write a 32-bit big-endian integer into buf. */
static void put_be32(uint8_t *buf, uint32_t v)
{
	buf[0] = (uint8_t)(v >> 24);
	buf[1] = (uint8_t)((v >> 16) & 0xFFU);
	buf[2] = (uint8_t)((v >> 8) & 0xFFU);
	buf[3] = (uint8_t)(v & 0xFFU);
}

/* Read a 16-bit big-endian integer from buf. */
static uint16_t get_be16(const uint8_t *buf)
{
	return (uint16_t)(((uint16_t)buf[0] << 8) | buf[1]);
}

/* Read a 32-bit big-endian integer from buf. */
static uint32_t get_be32(const uint8_t *buf)
{
	return ((uint32_t)buf[0] << 24) | ((uint32_t)buf[1] << 16) |
	       ((uint32_t)buf[2] << 8) | buf[3];
}

/* Read a 64-bit big-endian integer from buf. */
static uint64_t get_be64(const uint8_t *buf)
{
	return ((uint64_t)get_be32(buf) << 32) | get_be32(buf + 4);
}

/* Build an inbound Ethernet + IPv4 + TCP segment from the simulated FPGA peer. */
static void build_fpga_tcp_pkt(struct fpga_sim_peer *fpga, const struct itch_exchange *ex,
			       uint8_t flags, const uint8_t *payload, uint16_t pay_len,
			       struct itch_pkt_buf *pkt)
{
	uint8_t *ip = pkt->data + ITCH_ETH_HLEN;
	uint8_t *tcp = ip + ITCH_IPV4_HLEN;
	uint16_t tcp_len = (uint16_t)(ITCH_TCP_HLEN + pay_len);
	uint16_t ip_len = (uint16_t)(ITCH_IPV4_HLEN + tcp_len);

	memset(pkt->data, 0, ITCH_ETH_HLEN + ip_len);
	memcpy(pkt->data, ex->net.port1_host_mac, 6);
	memcpy(pkt->data + 6, fpga->mac, 6);
	put_be16(pkt->data + 12, ITCH_ETHERTYPE_IPV4);

	ip[0] = 0x45U;
	put_be16(ip + 2, ip_len);
	put_be16(ip + 6, 0x4000U);
	ip[8] = 64U;
	ip[9] = ITCH_IPPROTO_TCP;
	put_be32(ip + 12, fpga->ip);
	put_be32(ip + 16, ex->net.port1_host_ip);
	put_be16(ip + 10, itch_ipv4_checksum(ip, ITCH_IPV4_HLEN));

	put_be16(tcp, fpga->port);
	put_be16(tcp + 2, ex->net.ouch_host_port);
	put_be32(tcp + 4, fpga->seq);
	put_be32(tcp + 8, fpga->ack);
	tcp[12] = 0x50U;
	tcp[13] = flags;
	put_be16(tcp + 14, 65535U);
	if (pay_len > 0 && payload != NULL)
		memcpy(tcp + ITCH_TCP_HLEN, payload, pay_len);
	put_be16(tcp + 16, itch_l4_checksum(fpga->ip, ex->net.port1_host_ip,
					    ITCH_IPPROTO_TCP, tcp, tcp_len));
	pkt->len = (uint16_t)(ITCH_ETH_HLEN + ip_len);
	fpga->seq += pay_len;
	if (flags & (ITCH_TCP_SYN | ITCH_TCP_FIN))
		fpga->seq += 1U;
}

/* Verify IPv4 and TCP RFC 1071 checksums on an outbound exchange packet and extract SoupBinTCP. */
static const uint8_t *verify_exchange_tcp_pkt(struct fpga_sim_peer *fpga,
					      const struct itch_pkt_buf *pkt,
					      uint16_t *sb_len_out)
{
	const uint8_t *ip = pkt->data + ITCH_ETH_HLEN;
	const uint8_t *tcp = ip + ITCH_IPV4_HLEN;
	uint16_t ip_len = get_be16(ip + 2);
	uint16_t tcp_len = (uint16_t)(ip_len - ITCH_IPV4_HLEN);
	uint16_t pay_len = (uint16_t)(tcp_len - ITCH_TCP_HLEN);

	ASSERT_TRUE(get_be16(pkt->data + 12) == ITCH_ETHERTYPE_IPV4, "expected IPv4 ethertype");
	ASSERT_TRUE(itch_verify_ipv4_csum(ip, ITCH_IPV4_HLEN), "invalid outbound IPv4 checksum");
	ASSERT_TRUE(itch_verify_l4_csum(get_be32(ip + 12), get_be32(ip + 16),
					ITCH_IPPROTO_TCP, tcp, tcp_len),
		    "invalid outbound TCP checksum");
	fpga->ack = get_be32(tcp + 4) + pay_len + ((tcp[13] & ITCH_TCP_SYN) ? 1U : 0U);
	*sb_len_out = pay_len;
	return tcp + ITCH_TCP_HLEN;
}

/* Wrap an OUCH payload in SoupBinTCP 'U' and send it from the simulated FPGA to the exchange. */
static size_t send_fpga_ouch(struct fpga_sim_peer *fpga, struct itch_exchange *ex,
			     const uint8_t *ouch, uint16_t ouch_len,
			     struct itch_pkt_buf *out_pkts, size_t max_out)
{
	uint8_t sb[128];
	struct itch_pkt_buf rx;

	put_be16(sb, (uint16_t)(1U + ouch_len));
	sb[2] = 'U';
	memcpy(sb + 3, ouch, ouch_len);
	build_fpga_tcp_pkt(fpga, ex, (uint8_t)(ITCH_TCP_PSH | ITCH_TCP_ACK),
			   sb, (uint16_t)(3U + ouch_len), &rx);
	return itch_exchange_rx_frame(ex, rx.data, rx.len, out_pkts, max_out);
}

/* Format a 49-byte OUCH 'O' Enter Order payload matching FPGA ouch_io.sv. */
static void make_ouch_enter(uint8_t ouch[OUCH_ENTER_LEN], uint32_t token_id,
			    uint8_t side, uint32_t shares, const char *stock8,
			    uint32_t price, uint32_t tif)
{
	memset(ouch, 0, OUCH_ENTER_LEN);
	ouch[0] = 'O';
	itch_make_token(ouch + 1, token_id);
	ouch[15] = side;
	put_be32(ouch + 16, shares);
	memcpy(ouch + 20, stock8, 8);
	put_be32(ouch + 28, price);
	put_be32(ouch + 32, tif);
	memcpy(ouch + 36, "T3HF", 4);
	ouch[40] = (tif == 0) ? 'N' : 'Y';
	ouch[41] = 'P';
	ouch[42] = 'N';
	ouch[47] = 'N';
	ouch[48] = 'R';
}

/* Format a 19-byte OUCH 'X' Cancel Order payload matching FPGA ouch_io.sv. */
static void make_ouch_cancel(uint8_t ouch[OUCH_CANCEL_LEN], uint32_t orig_token_id)
{
	memset(ouch, 0, OUCH_CANCEL_LEN);
	ouch[0] = 'X';
	itch_make_token(ouch + 1, orig_token_id);
}

/* Format a 47-byte OUCH 'U' Replace Order payload matching FPGA ouch_io.sv. */
static void make_ouch_replace_ioc(uint8_t ouch[OUCH_REPLACE_LEN], uint32_t orig_token_id,
				  uint32_t new_token_id, uint32_t shares, uint32_t price)
{
	memset(ouch, 0, OUCH_REPLACE_LEN);
	ouch[0] = 'U';
	itch_make_token(ouch + 1, orig_token_id);
	itch_make_token(ouch + 15, new_token_id);
	put_be32(ouch + 29, shares);
	put_be32(ouch + 33, price);
	put_be32(ouch + 37, 0U);
	ouch[41] = 'N';
	ouch[42] = 'N';
}

/* Test RFC 1071 checksums, ARP reply generation, and both passive and active TCP handshakes. */
static void test_arp_and_tcp_handshake(void)
{
	struct itch_exchange *ex = itch_exchange_create(NULL);
	struct fpga_sim_peer fpga = {{0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE},
				     0x0A000102U, 4500U, 0x20000000U, 0, 1U};
	struct itch_pkt_buf req, out[4];
	uint16_t sb_len = 0;
	size_t n;

	ASSERT_TRUE(ex != NULL, "itch_exchange_create failed");
	memset(req.data, 0, ITCH_MIN_ETH_LEN);
	memset(req.data, 0xFF, 6);
	memcpy(req.data + 6, fpga.mac, 6);
	put_be16(req.data + 12, ITCH_ETHERTYPE_ARP);
	put_be16(req.data + 14, 1U);
	put_be16(req.data + 16, ITCH_ETHERTYPE_IPV4);
	req.data[18] = 6U;
	req.data[19] = 4U;
	put_be16(req.data + 20, 1U);
	memcpy(req.data + 22, fpga.mac, 6);
	put_be32(req.data + 28, fpga.ip);
	put_be32(req.data + 38, ex->net.port1_host_ip);
	req.len = ITCH_MIN_ETH_LEN;

	n = itch_exchange_rx_frame(ex, req.data, req.len, out, 4);
	ASSERT_TRUE(n == 1 && get_be16(out[0].data + 12) == ITCH_ETHERTYPE_ARP, "ARP reply missing");
	ASSERT_TRUE(get_be16(out[0].data + 20) == 2U, "ARP opcode must be 2 (Reply)");
	ASSERT_TRUE(memcmp(ex->net.port1_fpga_mac, fpga.mac, 6) == 0, "peer MAC not learned");

	build_fpga_tcp_pkt(&fpga, ex, ITCH_TCP_SYN, NULL, 0, &req);
	n = itch_exchange_rx_frame(ex, req.data, req.len, out, 4);
	ASSERT_TRUE(n == 1, "expected SYN-ACK");
	(void)verify_exchange_tcp_pkt(&fpga, &out[0], &sb_len);
	ASSERT_TRUE(sb_len == 0, "SYN-ACK has no payload");

	build_fpga_tcp_pkt(&fpga, ex, ITCH_TCP_ACK, NULL, 0, &req);
	n = itch_exchange_rx_frame(ex, req.data, req.len, out, 4);
	ASSERT_TRUE(n == 0 && ex->tcp_established, "TCP passive session not established");

	itch_build_tcp_syn(ex, &out[0]);
	ASSERT_TRUE(!ex->tcp_established, "active SYN resets established flag");
	fpga.ack = get_be32(out[0].data + ITCH_ETH_HLEN + ITCH_IPV4_HLEN + 4) + 1U;
	build_fpga_tcp_pkt(&fpga, ex, (uint8_t)(ITCH_TCP_SYN | ITCH_TCP_ACK), NULL, 0, &req);
	n = itch_exchange_rx_frame(ex, req.data, req.len, out, 4);
	ASSERT_TRUE(n == 1 && ex->tcp_established, "active TCP SYN-ACK -> ACK failed");

	itch_exchange_destroy(ex);
}

/* Verify MoldUDP64 packet framing, UDP checksums, and sequence-number progression. */
static void test_moldudp64_packing(const char *itch_path)
{
	struct itch_exchange *ex = itch_exchange_create(NULL);
	struct itch_dataset ds;
	struct itch_pkt_buf pkt;
	uint64_t expected_seq = 1ULL, total_msgs = 0;

	ASSERT_TRUE(ex != NULL, "itch_exchange_create failed");
	ASSERT_TRUE(itch_dataset_load(&ds, itch_path) == 0, "itch_dataset_load failed");
	ASSERT_TRUE(ds.record_count >= 30, "expected full scenario dataset");

	while (true) {
		uint64_t ts_ns = 0;
		size_t packed = itch_pack_next_moldudp64(
			ex, &ds, ITCH_DEFAULT_MOLD_MAX_PAYLOAD, 8U,
			&pkt, NULL, NULL, 0, &ts_ns);
		const uint8_t *ip = pkt.data + ITCH_ETH_HLEN;
		const uint8_t *udp = ip + ITCH_IPV4_HLEN;
		const uint8_t *mold = udp + ITCH_UDP_HLEN;
		uint16_t udp_len;

		if (packed == 0)
			break;
		udp_len = get_be16(udp + 4);
		ASSERT_TRUE(pkt.len <= ITCH_ETH_HLEN + ITCH_IPV4_HLEN + ITCH_UDP_HLEN +
				       ITCH_DEFAULT_MOLD_MAX_PAYLOAD,
			    "MoldUDP64 UDP payload exceeded 1400B cap");
		ASSERT_TRUE(itch_verify_ipv4_csum(ip, ITCH_IPV4_HLEN), "MoldUDP64 IPv4 csum bad");
		ASSERT_TRUE(itch_verify_l4_csum(get_be32(ip + 12), get_be32(ip + 16),
						ITCH_IPPROTO_UDP, udp, udp_len),
			    "MoldUDP64 UDP csum bad");
		ASSERT_TRUE(get_be16(udp + 2) == ITCH_DEFAULT_UDP_DST_PORT, "UDP dst port != 12345");
		ASSERT_TRUE(get_be64(mold + 10) == expected_seq, "MoldUDP64 seq mismatch");
		ASSERT_TRUE(get_be16(mold + 18) == packed, "MoldUDP64 msg_count mismatch");
		expected_seq += packed;
		total_msgs += packed;
	}
	ASSERT_TRUE(total_msgs == ds.record_count, "packed message total != dataset record_count");
	itch_dataset_unload(&ds);
	itch_exchange_destroy(ex);
}

/* Assert exact byte layout of an outbound OUCH 'A', 'U', 'E', or 'C' frame inside SoupBinTCP 'S'. */
static uint8_t check_ouch_reply_pkt(struct fpga_sim_peer *fpga, const struct itch_pkt_buf *pkt,
				    uint32_t expected_tok_id)
{
	uint16_t sb_len = 0;
	const uint8_t *sb = verify_exchange_tcp_pkt(fpga, pkt, &sb_len);
	const uint8_t *ouch;
	uint16_t pkt_len;

	ASSERT_TRUE(sb_len >= ITCH_SOUPBIN_HLEN + 1U, "SoupBinTCP frame too short");
	pkt_len = get_be16(sb);
	ASSERT_TRUE(sb_len == 2U + pkt_len && sb[2] == 'S', "expected SoupBinTCP 'S' frame");
	ouch = sb + 3U;
	ASSERT_TRUE(memcmp(ouch + 9, ITCH_TOKEN_PREFIX, 10) == 0, "token prefix mismatch");
	ASSERT_TRUE(get_be32(ouch + 19) == expected_tok_id, "token ID mismatch");
	if (ouch[0] == 'A')
		ASSERT_TRUE(pkt_len == 1U + OUCH_ACCEPTED_LEN && ouch[64] == 'L', "bad OUCH 'A'");
	else if (ouch[0] == 'U')
		ASSERT_TRUE(pkt_len == 1U + OUCH_REPLACED_LEN, "bad OUCH 'U'");
	else if (ouch[0] == 'E')
		ASSERT_TRUE(pkt_len == 1U + OUCH_EXECUTED_LEN && ouch[31] == 'A', "bad OUCH 'E'");
	else if (ouch[0] == 'C')
		ASSERT_TRUE(pkt_len == 1U + OUCH_CANCELED_LEN && ouch[27] == 'U', "bad OUCH 'C'");
	return ouch[0];
}

/* Step dataset until tracking number matches target_tracking, collecting any async OUCH fills. */
static size_t step_itch_until(struct itch_exchange *ex, struct itch_dataset *ds,
			      uint16_t target_tracking, struct itch_pkt_buf *out_pkts,
			      size_t max_out)
{
	size_t total_out = 0;
	const uint8_t *msg;
	uint16_t mlen;

	while (itch_dataset_next(ds, &msg, &mlen)) {
		struct itch_parsed_msg parsed;

		ASSERT_TRUE(itch_parse_msg(msg, mlen, &parsed) == 0, "itch_parse_msg failed");
		total_out += itch_exchange_on_itch_msg(ex, msg, mlen,
						       out_pkts + total_out,
						       max_out - total_out);
		if (parsed.tracking == target_tracking)
			break;
	}
	return total_out;
}

/* Verify Scenario 1 (+1 tick Win) against dummy.itch records up to tracking 18. */
static void verify_scenario_win(struct itch_exchange *ex, struct fpga_sim_peer *fpga,
				struct itch_dataset *ds)
{
	struct itch_pkt_buf out[ITCH_MAX_OUT_PKTS];
	uint8_t ouch[64];
	size_t n;

	ASSERT_TRUE(step_itch_until(ex, ds, 12, out, ITCH_MAX_OUT_PKTS) == 0, "no early fills");
	make_ouch_enter(ouch, 1U, 'B', 100U, "AAPL    ", 1755000U, 99999U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 1U) == 'A', "S1 entry 'A'");

	n = step_itch_until(ex, ds, 15, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 1U) == 'E', "S1 entry 'E'");
	ASSERT_TRUE(ex->stats.position_shares == 100, "S1 long 100 shares");

	make_ouch_enter(ouch, 2U, 'S', 100U, "AAPL    ", 1755100U, 99999U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 2U) == 'A', "S1 exit 'A'");

	n = step_itch_until(ex, ds, 18, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 2U) == 'E', "S1 exit 'E'");
	ASSERT_TRUE(ex->stats.wins == 1 && ex->stats.realized_pnl_px4 == 10000, "S1 +$1.00 win");
}

/* Verify Scenario 2 (weak-queue Cancel) and Scenario 3 (atomic 0-tick Replace-IOC Scratch). */
static void verify_scenarios_cancel_and_scratch(struct itch_exchange *ex,
						struct fpga_sim_peer *fpga,
						struct itch_dataset *ds)
{
	struct itch_pkt_buf out[ITCH_MAX_OUT_PKTS];
	uint8_t ouch[64];
	size_t n;

	ASSERT_TRUE(step_itch_until(ex, ds, 34, out, ITCH_MAX_OUT_PKTS) == 0, "S2 setup");
	make_ouch_enter(ouch, 3U, 'B', 100U, "AAPL    ", 1755000U, 99999U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 3U) == 'A', "S2 entry 'A'");
	make_ouch_cancel(ouch, 3U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_CANCEL_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 3U) == 'C', "S2 cancel 'C'");

	ASSERT_TRUE(step_itch_until(ex, ds, 52, out, ITCH_MAX_OUT_PKTS) == 0, "S3 setup");
	make_ouch_enter(ouch, 4U, 'B', 100U, "AAPL    ", 1755000U, 99999U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 4U) == 'A', "S3 entry 'A'");

	n = step_itch_until(ex, ds, 55, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 1 && check_ouch_reply_pkt(fpga, &out[0], 4U) == 'E', "S3 entry 'E'");
	make_ouch_enter(ouch, 5U, 'S', 100U, "AAPL    ", 1755100U, 99999U);
	(void)send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);

	ASSERT_TRUE(step_itch_until(ex, ds, 56, out, ITCH_MAX_OUT_PKTS) == 0, "S3 cushion drop");
	make_ouch_replace_ioc(ouch, 5U, 6U, 100U, 1755000U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_REPLACE_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 2 && check_ouch_reply_pkt(fpga, &out[0], 6U) == 'U', "S3 'U' replaced");
	ASSERT_TRUE(check_ouch_reply_pkt(fpga, &out[1], 6U) == 'E', "S3 'E' scratched");
	ASSERT_TRUE(ex->stats.scratches == 1 && ex->stats.position_shares == 0, "S3 0-tick scratch");

	(void)step_itch_until(ex, ds, 59, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(ex->book.trading_halted, "market close 'M' sets trading_halted");
}

/* Drive Win (+1 tick), Weak-Queue Cancel, and Atomic 0-Tick Scratch scenarios on dummy.itch. */
static void run_dummy_itch_scenarios(struct itch_exchange *ex, struct fpga_sim_peer *fpga,
				     const char *itch_path)
{
	struct itch_dataset ds;

	ASSERT_TRUE(itch_dataset_load(&ds, itch_path) == 0, "load dummy.itch failed");
	verify_scenario_win(ex, fpga, &ds);
	verify_scenarios_cancel_and_scratch(ex, fpga, &ds);
	itch_dataset_unload(&ds);
}

/* Verify -1 tick stop-loss accounting when a Replace-IOC misses and an IOC flatten crosses. */
static void test_adverse_loss_and_latency(struct itch_exchange *ex, struct fpga_sim_peer *fpga)
{
	uint8_t s_open[12] = {'S', 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 'Q'};
	uint8_t add_bid[36], add_ask[36], ouch[64];
	struct itch_pkt_buf out[ITCH_MAX_OUT_PKTS];
	size_t n;

	(void)itch_exchange_on_itch_msg(ex, s_open, sizeof(s_open), out, ITCH_MAX_OUT_PKTS);
	memset(add_bid, 0, sizeof(add_bid));
	add_bid[0] = 'A';
	put_be16(add_bid + 1, 1U);
	put_be32(add_bid + 15, 901U);
	add_bid[19] = 'B';
	put_be32(add_bid + 20, 200U);
	memcpy(add_bid + 24, "AAPL    ", 8);
	put_be32(add_bid + 32, 1754900U);
	(void)itch_exchange_on_itch_msg(ex, add_bid, sizeof(add_bid), out, ITCH_MAX_OUT_PKTS);

	memcpy(add_ask, add_bid, sizeof(add_ask));
	put_be32(add_ask + 15, 902U);
	add_ask[19] = 'S';
	put_be32(add_ask + 32, 1755000U);
	(void)itch_exchange_on_itch_msg(ex, add_ask, sizeof(add_ask), out, ITCH_MAX_OUT_PKTS);

	make_ouch_enter(ouch, 10U, 'B', 100U, "AAPL    ", 1755000U, 0U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 2 && check_ouch_reply_pkt(fpga, &out[1], 10U) == 'E', "IOC entry fill");

	make_ouch_enter(ouch, 11U, 'S', 100U, "AAPL    ", 1755100U, 99999U);
	(void)send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);

	/* Replace-IOC at $175.50 misses because best bid is $175.49 -> emits 'U' + 'C'. */
	make_ouch_replace_ioc(ouch, 11U, 12U, 100U, 1755000U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_REPLACE_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 2 && check_ouch_reply_pkt(fpga, &out[1], 12U) == 'C', "missed scratch 'C'");

	/* Flatten-stop IOC at $175.49 crosses best bid -> -1 tick loss (-$1.00). */
	make_ouch_enter(ouch, 13U, 'S', 100U, "AAPL    ", 1754900U, 0U);
	n = send_fpga_ouch(fpga, ex, ouch, OUCH_ENTER_LEN, out, ITCH_MAX_OUT_PKTS);
	ASSERT_TRUE(n == 2 && check_ouch_reply_pkt(fpga, &out[1], 13U) == 'E', "stop IOC fill");

	itch_exchange_record_latency(ex, 142ULL);
	itch_exchange_record_latency(ex, 158ULL);
	ASSERT_TRUE(ex->stats.wins == 1 && ex->stats.scratches == 1 && ex->stats.losses == 1,
		    "expected 1 win, 1 scratch, 1 loss");
	ASSERT_TRUE(ex->stats.realized_pnl_px4 == 0, "net PnL (+$1 + $0 - $1) must equal $0.00");
	ASSERT_TRUE(ex->latency.samples == 2 && ex->latency.min_ns == 142ULL &&
		    ex->latency.max_ns == 158ULL, "latency stats mismatch");
}

/* Run the full end-to-end virtual exchange test suite. */
static void run_end_to_end_suite(const char *itch_path)
{
	struct itch_exchange *ex = itch_exchange_create(NULL);
	struct fpga_sim_peer fpga = {{0x02, 0x00, 0x00, 0x00, 0x00, 0x02},
				     0x0A000102U, 4000U, 0x30000000U, 0, 1U};

	ASSERT_TRUE(ex != NULL, "itch_exchange_create failed");
	itch_exchange_set_target(ex, "AAPL", 0);
	run_dummy_itch_scenarios(ex, &fpga, itch_path);
	test_adverse_loss_and_latency(ex, &fpga);
	printf("PASS: MoldUDP64 + ARP/TCP/SoupBinTCP + OUCH 4.2 + FIFO Exchange "
	       "(wins=%" PRIu64 " scratches=%" PRIu64 " losses=%" PRIu64
	       " cancels=%" PRIu64 " replaces=%" PRIu64 ")\n",
	       ex->stats.wins, ex->stats.scratches, ex->stats.losses,
	       ex->stats.orders_canceled, ex->stats.orders_replaced);
	itch_exchange_destroy(ex);
}

/* Entry point for the portable pure-C protocol and virtual exchange test suite. */
int main(int argc, char **argv)
{
	const char *itch_path = (argc > 1) ? argv[1] : NULL;

	test_arp_and_tcp_handshake();
	if (itch_path != NULL) {
		test_moldudp64_packing(itch_path);
		run_end_to_end_suite(itch_path);
	} else {
		printf("PASS: ARP/TCP/SoupBinTCP handshake & checksum suite (pass dummy.itch for full replay)\n");
	}
	return 0;
}
