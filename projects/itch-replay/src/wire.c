/*
 * Wire formats shared by the host and the FPGA; layouts are in docs/protocol.md.
 */
#include "wire.h"

#include <string.h>

/* Fill an 8-byte, space-padded stock field from a ticker string. */
void wire_stock(uint8_t out[ITCH_STOCK_LEN], const char *ticker)
{
	size_t n = ticker ? strlen(ticker) : 0;
	size_t i;

	for (i = 0; i < ITCH_STOCK_LEN; i++)
		out[i] = (i < n) ? (uint8_t)ticker[i] : (uint8_t)' ';
}

/* Compute the RFC 1071 Internet checksum of a buffer. */
uint16_t wire_csum(const uint8_t *buf, size_t len)
{
	uint32_t sum = 0;
	size_t i;

	for (i = 0; i + 1 < len; i += 2)
		sum += be16(buf + i);
	if (len & 1U)
		sum += (uint32_t)buf[len - 1] << 8;
	while (sum >> 16)
		sum = (sum & 0xFFFFU) + (sum >> 16);
	return (uint16_t)~sum;
}

/* Compute the UDP checksum over the IPv4 pseudo-header and the UDP segment. */
static uint16_t udp_csum(uint32_t src, uint32_t dst, const uint8_t *udp, uint16_t len)
{
	uint8_t pseudo[12];
	uint32_t sum;
	uint16_t a, b, c;

	put_ben(pseudo, src, 4);
	put_ben(pseudo + 4, dst, 4);
	pseudo[8] = 0;
	pseudo[9] = 17;
	put_ben(pseudo + 10, len, 2);
	/* combine the two partial sums by un-complementing them */
	a = (uint16_t)~wire_csum(pseudo, sizeof(pseudo));
	b = (uint16_t)~wire_csum(udp, len);
	sum = (uint32_t)a + b;
	sum = (sum & 0xFFFFU) + (sum >> 16);
	c = (uint16_t)~sum;
	return c ? c : 0xFFFFU;	/* 0 means "no checksum" in UDP */
}

/* Build an Ethernet/IPv4/UDP frame around a payload, zero-padded to 60 bytes; returns its length or 0. */
uint16_t wire_udp_frame(uint8_t *out, const struct wire_addr *src, const struct wire_addr *dst,
			uint16_t sport, uint16_t dport, const uint8_t *payload, uint16_t len,
			uint16_t ip_id)
{
	uint8_t *ip = out + 14, *udp = out + 34;
	uint16_t flen = (uint16_t)(WIRE_HDR_LEN + len);

	if (len > WIRE_MAX_FRAME - WIRE_HDR_LEN)
		return 0;
	memcpy(out, dst->mac, 6);
	memcpy(out + 6, src->mac, 6);
	put_ben(out + 12, 0x0800, 2);
	ip[0] = 0x45;
	ip[1] = 0;
	put_ben(ip + 2, 28U + len, 2);
	put_ben(ip + 4, ip_id, 2);
	put_ben(ip + 6, 0x4000, 2);	/* DF */
	ip[8] = 64;
	ip[9] = 17;
	put_ben(ip + 10, 0, 2);
	put_ben(ip + 12, src->ip, 4);
	put_ben(ip + 16, dst->ip, 4);
	put_ben(ip + 10, wire_csum(ip, 20), 2);
	put_ben(udp, sport, 2);
	put_ben(udp + 2, dport, 2);
	put_ben(udp + 4, 8U + len, 2);
	put_ben(udp + 6, 0, 2);
	memcpy(udp + 8, payload, len);
	put_ben(udp + 6, udp_csum(src->ip, dst->ip, udp, (uint16_t)(8U + len)), 2);
	if (flen < WIRE_MIN_FRAME) {
		memset(out + flen, 0, WIRE_MIN_FRAME - flen);
		flen = WIRE_MIN_FRAME;
	}
	return flen;
}

/* Parse an Ethernet/IPv4/UDP frame; returns 0 if it is one, -1 otherwise. */
int wire_udp_parse(const uint8_t *frame, size_t len, struct wire_udp *out)
{
	const uint8_t *ip = frame + 14;
	size_t ihl, ulen;

	if (len < WIRE_HDR_LEN || be16(frame + 12) != 0x0800 || (ip[0] >> 4) != 4 || ip[9] != 17)
		return -1;
	ihl = (size_t)(ip[0] & 0x0FU) * 4U;
	if (ihl < 20 || len < 14 + ihl + 8)
		return -1;
	ulen = be16(ip + ihl + 4);
	if (ulen < 8 || 14 + ihl + ulen > len)
		return -1;
	memcpy(out->dst.mac, frame, 6);
	memcpy(out->src.mac, frame + 6, 6);
	out->src.ip = be32(ip + 12);
	out->dst.ip = be32(ip + 16);
	out->sport = be16(ip + ihl);
	out->dport = be16(ip + ihl + 2);
	out->payload = ip + ihl + 8;
	out->payload_len = (uint16_t)(ulen - 8);
	return 0;
}

/* Start an empty MoldUDP64 packet with the given session and first sequence number. */
void mold_begin(struct mold_pkt *p, const char session[MOLD_SESSION_LEN], uint64_t seq)
{
	memcpy(p->buf, session, MOLD_SESSION_LEN);
	put_ben(p->buf + 10, seq, 8);
	put_ben(p->buf + 18, 0, 2);
	p->len = MOLD_HDR_LEN;
	p->count = 0;
	p->kept = 0;
}

/* Append one message to a MoldUDP64 packet; returns false if it does not fit. */
bool mold_add(struct mold_pkt *p, const uint8_t *msg, uint16_t len)
{
	if ((size_t)p->len + 2U + len > MOLD_MAX_PAYLOAD)
		return false;
	put_ben(p->buf + p->len, len, 2);
	memcpy(p->buf + p->len + 2, msg, len);
	p->len = (uint16_t)(p->len + 2U + len);
	p->count++;
	put_ben(p->buf + 18, p->count, 2);
	return true;
}

/* Write the 11-byte ITCH header: type, locate, tracking number 0, timestamp. */
static void itch_hdr(uint8_t *out, uint8_t type, uint16_t locate, uint64_t ts)
{
	out[0] = type;
	put_ben(out + 1, locate, 2);
	put_ben(out + 3, 0, 2);
	put_ben(out + 5, ts, 6);
}

/* Build an ITCH 'A' Add Order (no MPID); returns ITCH_ADD_LEN. */
uint16_t itch_build_add(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref, uint8_t side,
			uint32_t shares, const uint8_t stock[ITCH_STOCK_LEN], uint32_t price)
{
	itch_hdr(out, 'A', locate, ts);
	put_ben(out + 11, ref, 8);
	out[19] = side;
	put_ben(out + 20, shares, 4);
	memcpy(out + 24, stock, ITCH_STOCK_LEN);
	put_ben(out + 32, price, 4);
	return ITCH_ADD_LEN;
}

/* Build an ITCH 'E' Order Executed; returns ITCH_EXEC_LEN. */
uint16_t itch_build_exec(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref,
			 uint32_t shares, uint64_t match)
{
	itch_hdr(out, 'E', locate, ts);
	put_ben(out + 11, ref, 8);
	put_ben(out + 19, shares, 4);
	put_ben(out + 23, match, 8);
	return ITCH_EXEC_LEN;
}

/* Build an ITCH 'D' Order Delete; returns ITCH_DELETE_LEN. */
uint16_t itch_build_delete(uint8_t *out, uint16_t locate, uint64_t ts, uint64_t ref)
{
	itch_hdr(out, 'D', locate, ts);
	put_ben(out + 11, ref, 8);
	return ITCH_DELETE_LEN;
}

/* Build an ITCH 'Q' Cross Trade with zero shares and price (type 'O' = opening cross); returns ITCH_CROSS_LEN. */
uint16_t itch_build_cross(uint8_t *out, uint16_t locate, uint64_t ts,
			  const uint8_t stock[ITCH_STOCK_LEN], uint8_t cross_type)
{
	itch_hdr(out, 'Q', locate, ts);
	put_ben(out + 11, 0, 8);
	memcpy(out + 19, stock, ITCH_STOCK_LEN);
	put_ben(out + 27, 0, 4);
	put_ben(out + 31, 0, 8);
	out[39] = cross_type;
	return ITCH_CROSS_LEN;
}

/* Parse an OUCH 5.0 Enter or Cancel Order; returns 0 on success, -1 if malformed. */
int ouch_parse_req(const uint8_t *msg, size_t len, struct ouch_req *out)
{
	memset(out, 0, sizeof(*out));
	if (len >= OUCH_ENTER_LEN && msg[0] == 'O') {
		out->type = 'O';
		out->token = be32(msg + 1);
		out->side = msg[5];
		out->qty = be32(msg + 6);
		memcpy(out->symbol, msg + 10, ITCH_STOCK_LEN);
		out->price = (uint32_t)ben(msg + 18, 8);
		return 0;
	}
	if (len >= OUCH_CANCEL_LEN && msg[0] == 'X') {
		out->type = 'X';
		out->token = be32(msg + 1);
		out->qty = be32(msg + 5);
		return 0;
	}
	return -1;
}

/* Build an OUCH 5.0 Enter Order (what the FPGA sends; used by tests); returns its length. */
uint16_t ouch_build_enter(uint8_t *out, uint32_t token, uint8_t side, uint32_t qty,
			  const uint8_t symbol[ITCH_STOCK_LEN], uint32_t price)
{
	memset(out, 0, OUCH_ENTER_LEN);
	out[0] = 'O';
	put_ben(out + 1, token, 4);
	out[5] = side;
	put_ben(out + 6, qty, 4);
	memcpy(out + 10, symbol, ITCH_STOCK_LEN);
	put_ben(out + 18, price, 8);
	out[26] = '0';
	out[27] = 'Y';
	out[28] = 'P';
	out[29] = 'N';
	out[30] = 'N';
	memset(out + 31, ' ', 14);
	return OUCH_ENTER_LEN;
}

/* Build an OUCH 5.0 Cancel Order (what the FPGA sends; used by tests); returns its length. */
uint16_t ouch_build_cancel(uint8_t *out, uint32_t token, uint32_t qty)
{
	memset(out, 0, OUCH_CANCEL_LEN);
	out[0] = 'X';
	put_ben(out + 1, token, 4);
	put_ben(out + 5, qty, 4);
	return OUCH_CANCEL_LEN;
}

/* Build an OUCH 5.0 Order Accepted; returns its length. */
uint16_t ouch_build_accepted(uint8_t *out, uint64_t ts, const struct ouch_req *rq, uint64_t ref)
{
	memset(out, 0, OUCH_ACCEPTED_LEN);
	out[0] = 'A';
	put_ben(out + 1, ts, 8);
	put_ben(out + 9, rq->token, 4);
	out[13] = rq->side;
	put_ben(out + 14, rq->qty, 4);
	memcpy(out + 18, rq->symbol, ITCH_STOCK_LEN);
	put_ben(out + 26, rq->price, 8);
	out[34] = '0';
	out[35] = 'Y';
	put_ben(out + 36, ref, 8);
	out[44] = 'P';
	out[45] = 'N';
	out[46] = 'N';
	out[47] = 'L';
	memset(out + 48, ' ', 14);
	return OUCH_ACCEPTED_LEN;
}

/* Build an OUCH 5.0 Order Executed; returns its length. */
uint16_t ouch_build_executed(uint8_t *out, uint64_t ts, uint32_t token, uint32_t qty,
			     uint32_t price, uint64_t match)
{
	memset(out, 0, OUCH_EXECUTED_LEN);
	out[0] = 'E';
	put_ben(out + 1, ts, 8);
	put_ben(out + 9, token, 4);
	put_ben(out + 13, qty, 4);
	put_ben(out + 17, price, 8);
	out[25] = 'A';
	put_ben(out + 26, match, 8);
	return OUCH_EXECUTED_LEN;
}

/* Build an OUCH 5.0 Order Canceled (reason 'U', user requested); returns its length. */
uint16_t ouch_build_canceled(uint8_t *out, uint64_t ts, uint32_t token, uint32_t qty)
{
	memset(out, 0, OUCH_CANCELED_LEN);
	out[0] = 'C';
	put_ben(out + 1, ts, 8);
	put_ben(out + 9, token, 4);
	put_ben(out + 13, qty, 4);
	out[17] = 'U';
	return OUCH_CANCELED_LEN;
}

/* Parse a telemetry payload; returns 0 on success, -1 if it is not one. */
int telem_parse(const uint8_t *p, size_t len, struct telem *out)
{
	if (len < TELEM_LEN || p[0] != 'T' || p[1] != 1)
		return -1;
	out->seq = be32(p + 2);
	out->ts = ben(p + 6, 6);
	out->flags = p[12];
	out->fault = p[13];
	out->state = p[14];
	out->bid = be32(p + 16);
	out->ask = be32(p + 20);
	out->spread = be32(p + 24);
	out->before = be32(p + 28);
	out->after = be32(p + 32);
	out->position = (int32_t)be32(p + 36);
	out->last_vol = be32(p + 40);
	out->drops = be16(p + 44);
	out->rx_bad = be16(p + 46);
	return 0;
}

/* Build a control payload (command, argument); returns CTRL_LEN. */
uint16_t ctrl_build(uint8_t *out, uint8_t cmd, uint8_t arg)
{
	out[0] = 'C';
	out[1] = 1;
	out[2] = cmd;
	out[3] = arg;
	return CTRL_LEN;
}
