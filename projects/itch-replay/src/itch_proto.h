/*
 * Portable C17 NASDAQ TotalView-ITCH 5.0, MoldUDP64, SoupBinTCP, OUCH 4.2,
 * local order book, and virtual FIFO exchange engine (zero DPDK dependencies).
 */
#ifndef ITCH_PROTO_H
#define ITCH_PROTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define ITCH_ETH_HLEN			14U
#define ITCH_IPV4_HLEN			20U
#define ITCH_UDP_HLEN			8U
#define ITCH_TCP_HLEN			20U
#define ITCH_MOLDUDP_HLEN		20U
#define ITCH_SOUPBIN_HLEN		3U
#define ITCH_ARP_PKT_LEN		42U
#define ITCH_MIN_ETH_LEN		60U
#define ITCH_MAX_FRAME_LEN		1518U
#define ITCH_DEFAULT_MOLD_MAX_PAYLOAD	1400U
#define ITCH_DEFAULT_UDP_SRC_PORT	12340U
#define ITCH_DEFAULT_UDP_DST_PORT	12345U
#define ITCH_DEFAULT_OUCH_HOST_PORT	4001U
#define ITCH_DEFAULT_OUCH_FPGA_PORT	4000U

#define ITCH_ETHERTYPE_IPV4		0x0800U
#define ITCH_ETHERTYPE_ARP		0x0806U
#define ITCH_IPPROTO_TCP		6U
#define ITCH_IPPROTO_UDP		17U

#define ITCH_TCP_FIN			0x01U
#define ITCH_TCP_SYN			0x02U
#define ITCH_TCP_RST			0x04U
#define ITCH_TCP_PSH			0x08U
#define ITCH_TCP_ACK			0x10U

#define ITCH_TOKEN_LEN			14U
#define ITCH_TOKEN_PREFIX		"T3HFT00000"
#define ITCH_TOKEN_PREFIX_LEN		10U
#define ITCH_STOCK_LEN			8U
#define ITCH_SESSION_LEN		10U

#define OUCH_ENTER_LEN			49U
#define OUCH_CANCEL_LEN			19U
#define OUCH_REPLACE_LEN		47U
#define OUCH_ACCEPTED_LEN		66U
#define OUCH_REPLACED_LEN		80U
#define OUCH_EXECUTED_LEN		40U
#define OUCH_CANCELED_LEN		28U

#define ITCH_BOOK_HASH_BITS		16U
#define ITCH_BOOK_HASH_SIZE		(1U << ITCH_BOOK_HASH_BITS)
#define ITCH_MAX_LEVELS			1024U
#define ITCH_MAX_VIRTUAL_ORDERS		64U
#define ITCH_MAX_OUT_PKTS		16U
#define ITCH_RX_STREAM_CAP		512U

struct itch_pkt_buf {
	uint8_t data[ITCH_MAX_FRAME_LEN];
	uint16_t len;
};

struct itch_net_cfg {
	uint8_t port0_src_mac[6];
	uint8_t port0_dst_mac[6];
	uint32_t port0_src_ip;
	uint32_t port0_dst_ip;
	uint16_t moldudp_src_port;
	uint16_t moldudp_dst_port;
	char session[ITCH_SESSION_LEN];
	uint8_t port1_host_mac[6];
	uint8_t port1_fpga_mac[6];
	uint32_t port1_host_ip;
	uint32_t port1_fpga_ip;
	uint16_t ouch_host_port;
	uint16_t ouch_fpga_port;
};

struct itch_parsed_msg {
	uint8_t type;
	uint16_t locate;
	uint16_t tracking;
	uint64_t timestamp_ns;
	uint64_t order_ref;
	uint64_t new_order_ref;
	uint8_t side;
	uint32_t shares;
	uint32_t price;
	uint8_t stock[ITCH_STOCK_LEN];
	uint8_t event_code;
	uint8_t printable;
};

struct itch_book_order {
	uint64_t order_ref;
	uint64_t arrival_seq;
	uint32_t shares;
	uint32_t price;
	uint16_t locate;
	uint8_t side;
	uint8_t state;
};

struct itch_price_level {
	uint32_t price;
	uint32_t bid_shares;
	uint32_t ask_shares;
	bool active;
};

struct itch_order_book {
	struct itch_book_order orders[ITCH_BOOK_HASH_SIZE];
	struct itch_price_level levels[ITCH_MAX_LEVELS];
	uint64_t next_arrival_seq;
	uint16_t target_locate;
	uint16_t active_locate;
	uint8_t target_stock[ITCH_STOCK_LEN];
	bool has_target_stock;
	bool trading_halted;
	uint32_t best_bid_px;
	uint32_t best_bid_sz;
	uint32_t best_ask_px;
	uint32_t best_ask_sz;
	uint64_t msg_count;
};

struct itch_virtual_order {
	bool active;
	uint8_t token[ITCH_TOKEN_LEN];
	uint32_t token_id;
	uint64_t order_ref;
	uint64_t entry_arrival_seq;
	uint8_t side;
	uint32_t shares;
	uint32_t price;
	uint32_t tif;
	uint8_t stock[ITCH_STOCK_LEN];
	uint32_t queue_ahead;
};

struct itch_latency_stats {
	uint64_t samples;
	uint64_t min_ns;
	uint64_t max_ns;
	uint64_t sum_ns;
};

struct itch_pnl_stats {
	int32_t position_shares;
	uint32_t avg_entry_px;
	int64_t open_round_pnl_px4;
	int64_t realized_pnl_px4;
	uint64_t wins;
	uint64_t scratches;
	uint64_t losses;
	uint64_t orders_entered;
	uint64_t orders_accepted;
	uint64_t orders_canceled;
	uint64_t orders_replaced;
	uint64_t fills;
	uint64_t filled_shares;
};

struct itch_exchange {
	struct itch_net_cfg net;
	struct itch_order_book book;
	struct itch_virtual_order vorders[ITCH_MAX_VIRTUAL_ORDERS];
	struct itch_pnl_stats stats;
	struct itch_latency_stats latency;
	uint64_t mold_seq_num;
	uint64_t next_order_ref;
	uint64_t next_match_num;
	uint64_t last_itch_ts_ns;
	uint16_t ipv4_id;
	bool tcp_established;
	bool peer_seq_valid;
	uint32_t host_seq;
	uint32_t fpga_nxt;
	uint8_t rx_stream[ITCH_RX_STREAM_CAP];
	size_t rx_stream_len;
};

struct itch_dataset {
	uint8_t *data;
	size_t size;
	size_t offset;
	uint64_t record_count;
};

/* Populate default MAC, IPv4, UDP, TCP, and MoldUDP64 session parameters. */
void itch_default_net_cfg(struct itch_net_cfg *cfg);

/* Initialize an exchange instance in place with optional network configuration. */
void itch_exchange_init(struct itch_exchange *ex, const struct itch_net_cfg *cfg);

/* Allocate and initialize a heap-backed exchange instance. */
struct itch_exchange *itch_exchange_create(const struct itch_net_cfg *cfg);

/* Free a heap-backed exchange instance created with itch_exchange_create. */
void itch_exchange_destroy(struct itch_exchange *ex);

/* Configure optional target stock ticker (space-padded up to 8 chars) and locate filter. */
void itch_exchange_set_target(struct itch_exchange *ex, const char *ticker, uint16_t locate);

/* Record one tick-to-trade latency sample in nanoseconds. */
void itch_exchange_record_latency(struct itch_exchange *ex, uint64_t latency_ns);

/* Encode a 14-byte FPGA order token ("T3HFT00000" + big-endian u32 id). */
void itch_make_token(uint8_t out_tok[ITCH_TOKEN_LEN], uint32_t token_id);

/* Extract the big-endian u32 token ID from bytes [10..13] of a 14-byte token. */
uint32_t itch_parse_token_id(const uint8_t tok[ITCH_TOKEN_LEN]);

/* Compute RFC 1071 16-bit one's-complement checksum over a byte buffer. */
uint16_t itch_ipv4_checksum(const uint8_t *hdr, size_t len);

/* Compute RFC 1071 TCP/UDP checksum with IPv4 pseudo-header. */
uint16_t itch_l4_checksum(uint32_t src_ip, uint32_t dst_ip, uint8_t proto,
			  const uint8_t *l4, size_t l4_len);

/* Return true if an IPv4 header's RFC 1071 checksum folds to 0xFFFF. */
bool itch_verify_ipv4_csum(const uint8_t *ip_hdr, size_t ip_hlen);

/* Return true if a TCP or UDP segment's RFC 1071 checksum is valid. */
bool itch_verify_l4_csum(uint32_t src_ip, uint32_t dst_ip, uint8_t proto,
			 const uint8_t *l4, size_t l4_len);

/* Parse a raw ITCH 5.0 message into structured fields; returns 0 on success. */
int itch_parse_msg(const uint8_t *buf, size_t len, struct itch_parsed_msg *out);

/* Return total resting market shares at (side, price) in the local order book. */
uint32_t itch_book_shares_at(const struct itch_order_book *book, uint8_t side, uint32_t price);

/* Process one ITCH 5.0 message, updating the book and emitting any triggered OUCH fills. */
size_t itch_exchange_on_itch_msg(struct itch_exchange *ex, const uint8_t *msg, uint16_t msg_len,
				 struct itch_pkt_buf *out_pkts, size_t max_out_pkts);

/* Build an Ethernet + IPv4 + UDP + MoldUDP64 frame and advance mold_seq_num. */
int itch_build_moldudp64_pkt(struct itch_exchange *ex, const uint8_t *payload,
			     uint16_t payload_len, uint16_t msg_count,
			     struct itch_pkt_buf *out_pkt);

/* Build an outbound ARP request on Port 1 asking for the FPGA's MAC address. */
void itch_build_arp_request(const struct itch_exchange *ex, struct itch_pkt_buf *out_pkt);

/* Build an outbound TCP SYN frame on Port 1 to actively initiate the OUCH session. */
void itch_build_tcp_syn(struct itch_exchange *ex, struct itch_pkt_buf *out_pkt);

/* Process an inbound Port 1 Ethernet frame (ARP or IPv4/TCP/SoupBinTCP/OUCH) and build replies. */
size_t itch_exchange_rx_frame(struct itch_exchange *ex, const uint8_t *frame, size_t frame_len,
			      struct itch_pkt_buf *out_pkts, size_t max_out_pkts);

/* Load and validate a length-prefixed binary ITCH 5.0 dataset from disk. */
int itch_dataset_load(struct itch_dataset *ds, const char *path);

/* Release memory owned by a loaded ITCH 5.0 dataset. */
void itch_dataset_unload(struct itch_dataset *ds);

/* Rewind a loaded ITCH 5.0 dataset back to its first record. */
void itch_dataset_rewind(struct itch_dataset *ds);

/* Read the next [u16 BE len][ITCH msg] record from a loaded dataset. */
bool itch_dataset_next(struct itch_dataset *ds, const uint8_t **msg_out, uint16_t *len_out);

/* Pack up to max_msgs ITCH records into one MoldUDP64 frame while updating the exchange. */
size_t itch_pack_next_moldudp64(struct itch_exchange *ex, struct itch_dataset *ds,
				uint16_t max_udp_payload, uint16_t max_msgs,
				struct itch_pkt_buf *mold_pkt,
				struct itch_pkt_buf *ouch_pkts, size_t *ouch_cnt,
				size_t max_ouch_pkts, uint64_t *first_ts_ns);

#endif /* ITCH_PROTO_H */
