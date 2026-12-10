/*
 * Wire formats shared by the host and the FPGA (docs/protocol.md): Ethernet/IPv4/UDP,
 * MoldUDP64, ITCH 5.0 messages the exchange injects, OUCH 5.0, telemetry and control.
 * Pure C17, no DPDK headers, so the unit tests and itch-filter build without DPDK.
 */
#ifndef WIRE_H
#define WIRE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define WIRE_MAX_FRAME		1518U
#define WIRE_HDR_LEN		42U	/* Ethernet 14 + IPv4 20 + UDP 8 */
#define WIRE_MIN_FRAME		60U	/* without FCS */
#define MOLD_HDR_LEN		20U
#define MOLD_MAX_PAYLOAD	1400U
#define MOLD_SESSION_LEN	10U

#define PORT_ITCH_SRC		12340U
#define PORT_ITCH_DST		12345U
#define PORT_OUCH_FPGA		4000U
#define PORT_OUCH_HOST		4001U
#define PORT_TELEM		4002U
#define PORT_CTRL		4003U

#define ITCH_ADD_LEN		36U
#define ITCH_EXEC_LEN		31U
#define ITCH_DELETE_LEN		19U
#define ITCH_CROSS_LEN		40U
#define ITCH_STOCK_LEN		8U

#define OUCH_ENTER_LEN		47U
#define OUCH_CANCEL_LEN		11U
#define OUCH_ACCEPTED_LEN	64U
#define OUCH_EXECUTED_LEN	36U
#define OUCH_CANCELED_LEN	20U

#define TELEM_LEN		48U
#define CTRL_LEN		4U
#define CTRL_HELLO		1U
#define CTRL_RESET		2U
#define CTRL_TRADE		3U

/* One endpoint: MAC and IPv4 address (host byte order). */
struct wire_addr {
	uint8_t mac[6];
	uint32_t ip;
};

/* A parsed IPv4/UDP frame; payload points into the frame. */
struct wire_udp {
	struct wire_addr src;
	struct wire_addr dst;
	uint16_t sport;
	uint16_t dport;
	const uint8_t *payload;
	uint16_t payload_len;
};

/* A MoldUDP64 packet being filled with messages. */
struct mold_pkt {
	uint8_t buf[MOLD_MAX_PAYLOAD];
	uint16_t len;
	uint16_t count;
	uint16_t kept;		/* messages the FPGA's pre-filter keeps (counted by the caller) */
};

/* An OUCH 5.0 request from the FPGA: Enter Order ('O') or Cancel Order ('X'). */
struct ouch_req {
	uint8_t type;
	uint32_t token;
	uint8_t side;		/* 'B' or 'S' (Enter only) */
	uint32_t qty;
	uint8_t symbol[ITCH_STOCK_LEN];
	uint32_t price;		/* low 32 bits of the 8-byte OUCH price */
};

/* One FPGA telemetry frame (UDP 4002). */
struct telem {
	uint32_t seq;
	uint64_t ts;
	uint8_t flags;
	uint8_t fault;
	uint8_t state;
	uint32_t bid;
	uint32_t ask;
	uint32_t spread;
	uint32_t before;
	uint32_t after;
	int32_t position;
	uint32_t last_vol;
	uint16_t drops;
	uint16_t rx_bad;
};

/* Read a big-endian 16-bit field. */
static inline uint16_t be16(const uint8_t *p)
{
	return (uint16_t)((p[0] << 8) | p[1]);
}

/* Read a big-endian 32-bit field. */
static inline uint32_t be32(const uint8_t *p)
{
	return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

/* Read a big-endian field of n bytes (n <= 8). */
static inline uint64_t ben(const uint8_t *p, unsigned int n)
{
	uint64_t v = 0;

	while (n-- > 0)
		v = (v << 8) | *p++;
	return v;
}

/* Write v as n big-endian bytes (n <= 8). */
static inline void put_ben(uint8_t *p, uint64_t v, unsigned int n)
{
	while (n-- > 0) {
		p[n] = (uint8_t)v;
		v >>= 8;
	}
}

/* Fill an 8-byte, space-padded stock field from a ticker string. */
void wire_stock(uint8_t out[ITCH_STOCK_LEN], const char *ticker);

/* Compute the RFC 1071 Internet checksum of a buffer. */
uint16_t wire_csum(const uint8_t *buf, size_t len);

/* Build an Ethernet/IPv4/UDP frame around a payload, zero-padded to 60 bytes; returns its length or 0. */
uint16_t wire_udp_frame(uint8_t *out, const struct wire_addr *src, const struct wire_addr *dst,
			uint16_t sport, uint16_t dport, const uint8_t *payload, uint16_t len,
			uint16_t ip_id);

/* Parse an Ethernet/IPv4/UDP frame; returns 0 if it is one, -1 otherwise. */
int wire_udp_parse(const uint8_t *frame, size_t len, struct wire_udp *out);

/* Start an empty MoldUDP64 packet with the given session and first sequence number. */
void mold_begin(struct mold_pkt *p, const char session[MOLD_SESSION_LEN], uint64_t seq);

/* Append one message to a MoldUDP64 packet; returns false if it does not fit. */
bool mold_add(struct mold_pkt *p, const uint8_t *msg, uint16_t len);

/* Build an ITCH 'A' Add Order (no MPID); returns ITCH_ADD_LEN. */
uint16_t itch_build_add(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref, uint8_t side,
			uint32_t shares, const uint8_t stock[ITCH_STOCK_LEN], uint32_t price);

/* Build an ITCH 'E' Order Executed; returns ITCH_EXEC_LEN. */
uint16_t itch_build_exec(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref,
			 uint32_t shares, uint64_t match);

/* Build an ITCH 'D' Order Delete; returns ITCH_DELETE_LEN. */
uint16_t itch_build_delete(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref);

/* Build an ITCH 'Q' Cross Trade with zero shares and price (type 'O' = opening cross); returns ITCH_CROSS_LEN. */
uint16_t itch_build_cross(uint8_t *out, uint16_t locate, uint64_t ts,
			  const uint8_t stock[ITCH_STOCK_LEN], uint8_t cross_type);

/* Parse an OUCH 5.0 Enter or Cancel Order; returns 0 on success, -1 if malformed. */
int ouch_parse_req(const uint8_t *msg, size_t len, struct ouch_req *out);

/* Build an OUCH 5.0 Enter Order (what the FPGA sends; used by tests); returns its length. */
uint16_t ouch_build_enter(uint8_t *out, uint32_t token, uint8_t side, uint32_t qty,
			  const uint8_t symbol[ITCH_STOCK_LEN], uint32_t price);

/* Build an OUCH 5.0 Cancel Order (what the FPGA sends; used by tests); returns its length. */
uint16_t ouch_build_cancel(uint8_t *out, uint32_t token, uint32_t qty);

/* Build an OUCH 5.0 Order Accepted; returns its length. */
uint16_t ouch_build_accepted(uint8_t *out, uint64_t ts, const struct ouch_req *rq, uint64_t ref);

/* Build an OUCH 5.0 Order Executed; returns its length. */
uint16_t ouch_build_executed(uint8_t *out, uint64_t ts, uint32_t token, uint32_t qty,
			     uint32_t price, uint64_t match);

/* Build an OUCH 5.0 Order Canceled (reason 'U', user requested); returns its length. */
uint16_t ouch_build_canceled(uint8_t *out, uint64_t ts, uint32_t token, uint32_t qty);

/* Parse a telemetry payload; returns 0 on success, -1 if it is not one. */
int telem_parse(const uint8_t *p, size_t len, struct telem *out);

/* Build a control payload (command, argument); returns CTRL_LEN. */
uint16_t ctrl_build(uint8_t *out, uint8_t cmd, uint8_t arg);

#endif /* WIRE_H */
