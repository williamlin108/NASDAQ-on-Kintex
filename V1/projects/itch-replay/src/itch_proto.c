/*
 * Portable C17 implementation of the ITCH 5.0 parser, MoldUDP64 framer,
 * local order book, ARP/IPv4/TCP/SoupBinTCP stack, OUCH 4.2 virtual FIFO
 * exchange, and Win/Scratch/Loss PnL + latency accounting.
 */
#include "itch_proto.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BOOK_SLOT_EMPTY		0U
#define BOOK_SLOT_USED		1U
#define BOOK_SLOT_TOMBSTONE	2U

/* Read a 16-bit big-endian unsigned integer from unaligned wire bytes. */
static uint16_t be16_read(const uint8_t *p)
{
	return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

/* Read a 32-bit big-endian unsigned integer from unaligned wire bytes. */
static uint32_t be32_read(const uint8_t *p)
{
	return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
	       ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

/* Read a 48-bit big-endian ITCH nanosecond timestamp into a 64-bit integer. */
static uint64_t be48_read(const uint8_t *p)
{
	return ((uint64_t)be16_read(p) << 32) | (uint64_t)be32_read(p + 2);
}

/* Read a 64-bit big-endian unsigned integer from unaligned wire bytes. */
static uint64_t be64_read(const uint8_t *p)
{
	return ((uint64_t)be32_read(p) << 32) | (uint64_t)be32_read(p + 4);
}

/* Write a 16-bit unsigned integer in big-endian byte order. */
static void be16_write(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v >> 8);
	p[1] = (uint8_t)(v & 0xFFU);
}

/* Write a 32-bit unsigned integer in big-endian byte order. */
static void be32_write(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24);
	p[1] = (uint8_t)((v >> 16) & 0xFFU);
	p[2] = (uint8_t)((v >> 8) & 0xFFU);
	p[3] = (uint8_t)(v & 0xFFU);
}

/* Write a 64-bit unsigned integer in big-endian byte order. */
static void be64_write(uint8_t *p, uint64_t v)
{
	be32_write(p, (uint32_t)(v >> 32));
	be32_write(p + 4, (uint32_t)(v & 0xFFFFFFFFULL));
}

/* Encode a 14-byte FPGA order token ("T3HFT00000" + big-endian u32 id). */
void itch_make_token(uint8_t out_tok[ITCH_TOKEN_LEN], uint32_t token_id)
{
	memcpy(out_tok, ITCH_TOKEN_PREFIX, ITCH_TOKEN_PREFIX_LEN);
	be32_write(out_tok + ITCH_TOKEN_PREFIX_LEN, token_id);
}

/* Extract the big-endian u32 token ID from bytes [10..13] of a 14-byte token. */
uint32_t itch_parse_token_id(const uint8_t tok[ITCH_TOKEN_LEN])
{
	return be32_read(tok + ITCH_TOKEN_PREFIX_LEN);
}

/* Accumulate 16-bit big-endian words of a byte buffer into a running sum. */
static uint32_t csum_accumulate(uint32_t sum, const uint8_t *buf, size_t len)
{
	size_t i = 0;

	while (i + 1 < len) {
		sum += ((uint32_t)buf[i] << 8) | (uint32_t)buf[i + 1];
		i += 2;
	}
	if (i < len)
		sum += (uint32_t)buf[i] << 8;
	return sum;
}

/* Fold a 32-bit carry sum into a 16-bit one's-complement sum. */
static uint16_t csum_fold(uint32_t sum)
{
	while (sum >> 16)
		sum = (sum & 0xFFFFU) + (sum >> 16);
	return (uint16_t)sum;
}

/* Compute RFC 1071 16-bit one's-complement checksum over a byte buffer. */
uint16_t itch_ipv4_checksum(const uint8_t *hdr, size_t len)
{
	return (uint16_t)(~csum_fold(csum_accumulate(0, hdr, len)) & 0xFFFFU);
}

/* Compute RFC 1071 TCP/UDP checksum with IPv4 pseudo-header. */
uint16_t itch_l4_checksum(uint32_t src_ip, uint32_t dst_ip, uint8_t proto,
			  const uint8_t *l4, size_t l4_len)
{
	uint32_t sum = 0;
	uint16_t csum;

	sum += (src_ip >> 16) + (src_ip & 0xFFFFU);
	sum += (dst_ip >> 16) + (dst_ip & 0xFFFFU);
	sum += (uint32_t)proto;
	sum += (uint32_t)l4_len;
	sum = csum_accumulate(sum, l4, l4_len);
	csum = (uint16_t)(~csum_fold(sum) & 0xFFFFU);
	if (proto == ITCH_IPPROTO_UDP && csum == 0)
		return 0xFFFFU;
	return csum;
}

/* Return true if an IPv4 header's RFC 1071 checksum folds to 0xFFFF. */
bool itch_verify_ipv4_csum(const uint8_t *ip_hdr, size_t ip_hlen)
{
	return csum_fold(csum_accumulate(0, ip_hdr, ip_hlen)) == 0xFFFFU;
}

/* Return true if a TCP or UDP segment's RFC 1071 checksum is valid. */
bool itch_verify_l4_csum(uint32_t src_ip, uint32_t dst_ip, uint8_t proto,
			 const uint8_t *l4, size_t l4_len)
{
	uint32_t sum = 0;

	if (proto == ITCH_IPPROTO_UDP && l4_len >= 8 && be16_read(l4 + 6) == 0)
		return true;
	sum += (src_ip >> 16) + (src_ip & 0xFFFFU);
	sum += (dst_ip >> 16) + (dst_ip & 0xFFFFU);
	sum += (uint32_t)proto;
	sum += (uint32_t)l4_len;
	sum = csum_accumulate(sum, l4, l4_len);
	return csum_fold(sum) == 0xFFFFU;
}

/* Find or allocate a price level slot in the local order book. */
static struct itch_price_level *book_find_level(struct itch_order_book *book,
						uint32_t price, bool create)
{
	struct itch_price_level *free_lvl = NULL;
	size_t i;

	for (i = 0; i < ITCH_MAX_LEVELS; i++) {
		if (book->levels[i].active && book->levels[i].price == price)
			return &book->levels[i];
		if (!book->levels[i].active && free_lvl == NULL)
			free_lvl = &book->levels[i];
	}
	if (!create || free_lvl == NULL)
		return NULL;
	free_lvl->price = price;
	free_lvl->bid_shares = 0;
	free_lvl->ask_shares = 0;
	free_lvl->active = true;
	return free_lvl;
}

/* Recompute best bid and best ask across active price levels. */
static void book_recompute_bbo(struct itch_order_book *book)
{
	uint32_t best_bid_px = 0, best_bid_sz = 0;
	uint32_t best_ask_px = 0, best_ask_sz = 0;
	size_t i;

	for (i = 0; i < ITCH_MAX_LEVELS; i++) {
		const struct itch_price_level *lvl = &book->levels[i];

		if (!lvl->active)
			continue;
		if (lvl->bid_shares > 0 && (best_bid_sz == 0 || lvl->price > best_bid_px)) {
			best_bid_px = lvl->price;
			best_bid_sz = lvl->bid_shares;
		}
		if (lvl->ask_shares > 0 && (best_ask_sz == 0 || lvl->price < best_ask_px)) {
			best_ask_px = lvl->price;
			best_ask_sz = lvl->ask_shares;
		}
	}
	book->best_bid_px = best_bid_px;
	book->best_bid_sz = best_bid_sz;
	book->best_ask_px = best_ask_px;
	book->best_ask_sz = best_ask_sz;
}

/* Add shares to a price level and refresh the cached BBO. */
static void book_add_level_shares(struct itch_order_book *book, uint8_t side,
				  uint32_t price, uint32_t shares)
{
	struct itch_price_level *lvl;

	if (shares == 0)
		return;
	lvl = book_find_level(book, price, true);
	if (lvl == NULL)
		return;
	if (side == 'B')
		lvl->bid_shares += shares;
	else if (side == 'S')
		lvl->ask_shares += shares;
	book_recompute_bbo(book);
}

/* Subtract shares from a price level (saturating at 0) and refresh the BBO. */
static void book_sub_level_shares(struct itch_order_book *book, uint8_t side,
				  uint32_t price, uint32_t shares)
{
	struct itch_price_level *lvl = book_find_level(book, price, false);

	if (lvl == NULL)
		return;
	if (side == 'B')
		lvl->bid_shares = (lvl->bid_shares > shares) ? (lvl->bid_shares - shares) : 0;
	else if (side == 'S')
		lvl->ask_shares = (lvl->ask_shares > shares) ? (lvl->ask_shares - shares) : 0;
	if (lvl->bid_shares == 0 && lvl->ask_shares == 0)
		lvl->active = false;
	book_recompute_bbo(book);
}

/* Return total resting market shares at (side, price) in the local order book. */
uint32_t itch_book_shares_at(const struct itch_order_book *book, uint8_t side, uint32_t price)
{
	size_t i;

	for (i = 0; i < ITCH_MAX_LEVELS; i++) {
		if (!book->levels[i].active || book->levels[i].price != price)
			continue;
		return (side == 'B') ? book->levels[i].bid_shares : book->levels[i].ask_shares;
	}
	return 0;
}

/* Mix a 64-bit ITCH order reference into an open-addressing bucket index. */
static uint32_t hash_order_ref(uint64_t order_ref)
{
	uint64_t h = order_ref * 0x9E3779B97F4A7C15ULL;

	h ^= h >> 32;
	return (uint32_t)(h & (ITCH_BOOK_HASH_SIZE - 1U));
}

/* Look up an active market order in the hash table by order_ref. */
static struct itch_book_order *book_lookup_order(struct itch_order_book *book, uint64_t order_ref)
{
	uint32_t idx = hash_order_ref(order_ref);
	uint32_t step;

	for (step = 0; step < ITCH_BOOK_HASH_SIZE; step++) {
		struct itch_book_order *slot = &book->orders[(idx + step) & (ITCH_BOOK_HASH_SIZE - 1U)];

		if (slot->state == BOOK_SLOT_EMPTY)
			return NULL;
		if (slot->state == BOOK_SLOT_USED && slot->order_ref == order_ref)
			return slot;
	}
	return NULL;
}

/* Insert or overwrite an order in the local order book and update level depth. */
static void book_insert_order(struct itch_order_book *book, uint64_t order_ref,
			      uint16_t locate, uint8_t side, uint32_t price, uint32_t shares)
{
	uint32_t idx = hash_order_ref(order_ref);
	struct itch_book_order *tomb = NULL;
	uint32_t step;

	for (step = 0; step < ITCH_BOOK_HASH_SIZE; step++) {
		struct itch_book_order *s = &book->orders[(idx + step) & (ITCH_BOOK_HASH_SIZE - 1U)];

		if (s->state == BOOK_SLOT_USED && s->order_ref == order_ref) {
			book_sub_level_shares(book, s->side, s->price, s->shares);
			tomb = s;
			break;
		}
		if (s->state == BOOK_SLOT_TOMBSTONE && tomb == NULL)
			tomb = s;
		if (s->state == BOOK_SLOT_EMPTY) {
			if (tomb == NULL)
				tomb = s;
			break;
		}
	}
	if (tomb == NULL)
		return;
	tomb->order_ref = order_ref;
	tomb->arrival_seq = ++book->next_arrival_seq;
	tomb->shares = shares;
	tomb->price = price;
	tomb->locate = locate;
	tomb->side = side;
	tomb->state = BOOK_SLOT_USED;
	book_add_level_shares(book, side, price, shares);
}

/* Remove up to delta shares from a book order (0 means delete all) and return removed count. */
static uint32_t book_remove_order_shares(struct itch_order_book *book,
					 struct itch_book_order *ord, uint32_t delta)
{
	uint32_t rem;

	if (ord == NULL || ord->state != BOOK_SLOT_USED)
		return 0;
	rem = (delta == 0 || delta >= ord->shares) ? ord->shares : delta;
	ord->shares -= rem;
	book_sub_level_shares(book, ord->side, ord->price, rem);
	if (ord->shares == 0)
		ord->state = BOOK_SLOT_TOMBSTONE;
	return rem;
}

/* Decode ITCH 'A', 'F', and 'P' fields that share common side/shares/stock/price offsets. */
static int parse_itch_add_or_trade(const uint8_t *buf, size_t len, struct itch_parsed_msg *out)
{
	size_t min_len = (out->type == 'A') ? 36U : ((out->type == 'F') ? 40U : 44U);

	if (len < min_len)
		return -1;
	out->order_ref = be64_read(buf + 11);
	out->side = buf[19];
	out->shares = be32_read(buf + 20);
	memcpy(out->stock, buf + 24, ITCH_STOCK_LEN);
	out->price = be32_read(buf + 32);
	out->printable = (out->type == 'P') ? 1U : 0U;
	return 0;
}

/* Decode ITCH 'E', 'C', 'X', 'D', and 'U' order-modification messages. */
static int parse_itch_modify(const uint8_t *buf, size_t len, struct itch_parsed_msg *out)
{
	if (out->type == 'E' && len >= 31U) {
		out->order_ref = be64_read(buf + 11);
		out->shares = be32_read(buf + 19);
		out->printable = 1U;
		return 0;
	}
	if (out->type == 'C' && len >= 36U) {
		out->order_ref = be64_read(buf + 11);
		out->shares = be32_read(buf + 19);
		out->printable = (buf[31] == 'Y') ? 1U : 0U;
		out->price = be32_read(buf + 32);
		return 0;
	}
	if (out->type == 'X' && len >= 23U) {
		out->order_ref = be64_read(buf + 11);
		out->shares = be32_read(buf + 19);
		return 0;
	}
	if (out->type == 'D' && len >= 19U) {
		out->order_ref = be64_read(buf + 11);
		return 0;
	}
	if (out->type == 'U' && len >= 35U) {
		out->order_ref = be64_read(buf + 11);
		out->new_order_ref = be64_read(buf + 19);
		out->shares = be32_read(buf + 27);
		out->price = be32_read(buf + 31);
		return 0;
	}
	return -1;
}

/* Parse a raw ITCH 5.0 message into structured fields; returns 0 on success. */
int itch_parse_msg(const uint8_t *buf, size_t len, struct itch_parsed_msg *out)
{
	if (buf == NULL || out == NULL || len < 11U)
		return -1;
	memset(out, 0, sizeof(*out));
	out->type = buf[0];
	out->locate = be16_read(buf + 1);
	out->tracking = be16_read(buf + 3);
	out->timestamp_ns = be48_read(buf + 5);

	switch (out->type) {
	case 'S':
		if (len < 12U)
			return -1;
		out->event_code = buf[11];
		return 0;
	case 'R':
		if (len < 39U)
			return -1;
		memcpy(out->stock, buf + 11, ITCH_STOCK_LEN);
		return 0;
	case 'H':
		if (len < 25U)
			return -1;
		memcpy(out->stock, buf + 11, ITCH_STOCK_LEN);
		out->event_code = buf[19];
		return 0;
	case 'A':
	case 'F':
	case 'P':
		return parse_itch_add_or_trade(buf, len, out);
	case 'E':
	case 'C':
	case 'X':
	case 'D':
	case 'U':
		return parse_itch_modify(buf, len, out);
	default:
		return 0;
	}
}

/* Classify a completed flat round-trip into Win, Scratch, or Loss counters. */
static void finish_round_trip(struct itch_pnl_stats *st)
{
	if (st->open_round_pnl_px4 > 0)
		st->wins++;
	else if (st->open_round_pnl_px4 == 0)
		st->scratches++;
	else
		st->losses++;
	st->open_round_pnl_px4 = 0;
	st->avg_entry_px = 0;
}

/* Update position, cost basis, realized PnL, and Win/Scratch/Loss counters on a fill. */
static void record_fill_pnl(struct itch_pnl_stats *st, uint8_t side,
			    uint32_t shares, uint32_t exec_px)
{
	int32_t signed_qty = (side == 'B') ? (int32_t)shares : -(int32_t)shares;
	int32_t pos = st->position_shares;

	st->fills++;
	st->filled_shares += shares;
	if (pos == 0 || (pos > 0 && signed_qty > 0) || (pos < 0 && signed_qty < 0)) {
		uint64_t old_abs = (uint64_t)(pos >= 0 ? pos : -pos);
		uint64_t new_abs = old_abs + shares;

		st->avg_entry_px = (uint32_t)((old_abs * st->avg_entry_px +
					       (uint64_t)shares * exec_px) / new_abs);
		st->position_shares = pos + signed_qty;
		return;
	}
	{
		uint32_t abs_pos = (uint32_t)(pos > 0 ? pos : -pos);
		uint32_t closed = (shares < abs_pos) ? shares : abs_pos;
		int64_t diff = (pos > 0) ? ((int64_t)exec_px - (int64_t)st->avg_entry_px)
					 : ((int64_t)st->avg_entry_px - (int64_t)exec_px);
		int64_t pnl = diff * (int64_t)closed;

		st->open_round_pnl_px4 += pnl;
		st->realized_pnl_px4 += pnl;
		st->position_shares = pos + signed_qty;
		if (st->position_shares == 0)
			finish_round_trip(st);
		else if ((pos > 0 && st->position_shares < 0) ||
			 (pos < 0 && st->position_shares > 0)) {
			finish_round_trip(st);
			st->avg_entry_px = exec_px;
		}
	}
}

/* Write a 14-byte Ethernet II header into pkt. */
static void write_eth_hdr(uint8_t *pkt, const uint8_t dst_mac[6],
			  const uint8_t src_mac[6], uint16_t ethertype)
{
	memcpy(pkt, dst_mac, 6);
	memcpy(pkt + 6, src_mac, 6);
	be16_write(pkt + 12, ethertype);
}

/* Write a 20-byte IPv4 header with exact RFC 1071 header checksum. */
static void write_ipv4_hdr(uint8_t *ip, uint16_t total_len, uint16_t id,
			   uint8_t proto, uint32_t src_ip, uint32_t dst_ip)
{
	memset(ip, 0, ITCH_IPV4_HLEN);
	ip[0] = 0x45U;
	be16_write(ip + 2, total_len);
	be16_write(ip + 4, id);
	be16_write(ip + 6, 0x4000U);
	ip[8] = 64U;
	ip[9] = proto;
	be32_write(ip + 12, src_ip);
	be32_write(ip + 16, dst_ip);
	be16_write(ip + 10, itch_ipv4_checksum(ip, ITCH_IPV4_HLEN));
}

/* Build an Ethernet + IPv4 + TCP segment on Port 1 and advance host_seq. */
static void build_tcp_segment(struct itch_exchange *ex, uint8_t flags,
			      const uint8_t *payload, uint16_t payload_len,
			      struct itch_pkt_buf *out_pkt)
{
	uint8_t *ip = out_pkt->data + ITCH_ETH_HLEN;
	uint8_t *tcp = ip + ITCH_IPV4_HLEN;
	uint16_t tcp_len = (uint16_t)(ITCH_TCP_HLEN + payload_len);
	uint16_t ip_len = (uint16_t)(ITCH_IPV4_HLEN + tcp_len);

	write_eth_hdr(out_pkt->data, ex->net.port1_fpga_mac,
		      ex->net.port1_host_mac, ITCH_ETHERTYPE_IPV4);
	write_ipv4_hdr(ip, ip_len, ++ex->ipv4_id, ITCH_IPPROTO_TCP,
		       ex->net.port1_host_ip, ex->net.port1_fpga_ip);
	memset(tcp, 0, ITCH_TCP_HLEN);
	be16_write(tcp, ex->net.ouch_host_port);
	be16_write(tcp + 2, ex->net.ouch_fpga_port);
	be32_write(tcp + 4, ex->host_seq);
	be32_write(tcp + 8, (flags & ITCH_TCP_ACK) ? ex->fpga_nxt : 0U);
	tcp[12] = 0x50U;
	tcp[13] = flags;
	be16_write(tcp + 14, 65535U);
	if (payload_len > 0 && payload != NULL)
		memcpy(tcp + ITCH_TCP_HLEN, payload, payload_len);
	be16_write(tcp + 16, itch_l4_checksum(ex->net.port1_host_ip,
					      ex->net.port1_fpga_ip,
					      ITCH_IPPROTO_TCP, tcp, tcp_len));
	out_pkt->len = (uint16_t)(ITCH_ETH_HLEN + ip_len);
	ex->host_seq += payload_len;
	if (flags & (ITCH_TCP_SYN | ITCH_TCP_FIN))
		ex->host_seq += 1U;
}

/* Wrap a raw SoupBinTCP packet inside a PSH|ACK TCP segment if output space permits. */
static void emit_soupbin_pkt(struct itch_exchange *ex, uint8_t pkt_type,
			     const uint8_t *ouch_msg, uint16_t ouch_len,
			     struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			     size_t max_out_pkts)
{
	uint8_t sb[ITCH_SOUPBIN_HLEN + 128U];

	if (out_pkts == NULL || *out_cnt >= max_out_pkts || ouch_len > 128U)
		return;
	be16_write(sb, (uint16_t)(1U + ouch_len));
	sb[2] = pkt_type;
	if (ouch_len > 0 && ouch_msg != NULL)
		memcpy(sb + ITCH_SOUPBIN_HLEN, ouch_msg, ouch_len);
	build_tcp_segment(ex, (uint8_t)(ITCH_TCP_PSH | ITCH_TCP_ACK),
			  sb, (uint16_t)(ITCH_SOUPBIN_HLEN + ouch_len),
			  &out_pkts[(*out_cnt)++]);
}

/* Format a 66-byte OUCH 4.2 'A' (Order Accepted) message matching FPGA ouch_io.sv. */
static void build_ouch_accepted(uint8_t out[OUCH_ACCEPTED_LEN], uint64_t ts_ns,
				const uint8_t tok[ITCH_TOKEN_LEN], uint8_t side,
				uint32_t shares, const uint8_t stock[ITCH_STOCK_LEN],
				uint32_t price, uint32_t tif, uint8_t display,
				uint64_t order_ref)
{
	memset(out, 0, OUCH_ACCEPTED_LEN);
	out[0] = 'A';
	be64_write(out + 1, ts_ns);
	memcpy(out + 9, tok, ITCH_TOKEN_LEN);
	out[23] = side;
	be32_write(out + 24, shares);
	memcpy(out + 28, stock, ITCH_STOCK_LEN);
	be32_write(out + 36, price);
	be32_write(out + 40, tif);
	memcpy(out + 44, "T3HF", 4);
	out[48] = display;
	be64_write(out + 49, order_ref);
	out[57] = 'P';
	out[58] = 'N';
	be32_write(out + 59, 0);
	out[63] = 'N';
	out[64] = 'L';
	out[65] = ' ';
}

/* Format an 80-byte OUCH 4.2 'U' (Order Replaced) message matching FPGA ouch_io.sv. */
static void build_ouch_replaced(uint8_t out[OUCH_REPLACED_LEN], uint64_t ts_ns,
				const uint8_t new_tok[ITCH_TOKEN_LEN], uint8_t side,
				uint32_t shares, const uint8_t stock[ITCH_STOCK_LEN],
				uint32_t price, uint32_t tif, uint64_t order_ref,
				const uint8_t orig_tok[ITCH_TOKEN_LEN])
{
	build_ouch_accepted(out, ts_ns, new_tok, side, shares, stock, price, tif,
			    (tif == 0) ? 'N' : 'Y', order_ref);
	out[0] = 'U';
	memcpy(out + 66, orig_tok, ITCH_TOKEN_LEN);
}

/* Format a 40-byte OUCH 4.2 'E' (Order Executed) message matching FPGA ouch_io.sv. */
static void build_ouch_executed(uint8_t out[OUCH_EXECUTED_LEN], uint64_t ts_ns,
				const uint8_t tok[ITCH_TOKEN_LEN], uint32_t exec_shares,
				uint32_t exec_price, uint64_t match_num)
{
	memset(out, 0, OUCH_EXECUTED_LEN);
	out[0] = 'E';
	be64_write(out + 1, ts_ns);
	memcpy(out + 9, tok, ITCH_TOKEN_LEN);
	be32_write(out + 23, exec_shares);
	be32_write(out + 27, exec_price);
	out[31] = 'A';
	be64_write(out + 32, match_num);
}

/* Format a 28-byte OUCH 4.2 'C' (Order Canceled) message matching FPGA ouch_io.sv. */
static void build_ouch_canceled(uint8_t out[OUCH_CANCELED_LEN], uint64_t ts_ns,
				const uint8_t tok[ITCH_TOKEN_LEN], uint32_t dec_shares)
{
	memset(out, 0, OUCH_CANCELED_LEN);
	out[0] = 'C';
	be64_write(out + 1, ts_ns);
	memcpy(out + 9, tok, ITCH_TOKEN_LEN);
	be32_write(out + 23, dec_shares);
	out[27] = 'U';
}

/* Execute fill_shares of a resting virtual order, update PnL, and emit OUCH 'E'. */
static void fill_virtual_order(struct itch_exchange *ex, struct itch_virtual_order *vo,
			       uint32_t fill_shares, uint32_t exec_px,
			       struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			       size_t max_out_pkts)
{
	uint8_t ouch[OUCH_EXECUTED_LEN];
	uint32_t qty = (fill_shares < vo->shares) ? fill_shares : vo->shares;

	if (qty == 0)
		return;
	vo->shares -= qty;
	if (vo->shares == 0)
		vo->active = false;
	record_fill_pnl(&ex->stats, vo->side, qty, exec_px);
	build_ouch_executed(ouch, ex->last_itch_ts_ns, vo->token, qty,
			    exec_px, ++ex->next_match_num);
	emit_soupbin_pkt(ex, 'S', ouch, OUCH_EXECUTED_LEN,
			 out_pkts, out_cnt, max_out_pkts);
}

/* Advance resting virtual queue_ahead when an older book order at the same level cancels. */
static void vorders_on_cancel(struct itch_exchange *ex, const struct itch_book_order *ord,
			      uint32_t removed_shares)
{
	size_t i;

	if (ord == NULL || removed_shares == 0)
		return;
	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS; i++) {
		struct itch_virtual_order *vo = &ex->vorders[i];

		if (!vo->active || vo->side != ord->side || vo->price != ord->price)
			continue;
		if (ord->arrival_seq <= vo->entry_arrival_seq) {
			vo->queue_ahead = (vo->queue_ahead > removed_shares)
					  ? (vo->queue_ahead - removed_shares) : 0;
		}
	}
}

/* Advance FIFO queue and fill resting virtual orders on ITCH 'E'/'C' executions. */
static void vorders_on_exec(struct itch_exchange *ex, uint8_t resting_side,
			    uint32_t px, uint32_t exec_shares,
			    struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			    size_t max_out_pkts)
{
	uint32_t rem_aggr = exec_shares;
	size_t i;

	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS && rem_aggr > 0; i++) {
		struct itch_virtual_order *vo = &ex->vorders[i];
		bool traded_through;

		if (!vo->active || vo->side != resting_side)
			continue;
		traded_through = (vo->side == 'B' && px < vo->price) ||
				 (vo->side == 'S' && px > vo->price);
		if (traded_through) {
			vo->queue_ahead = 0;
			fill_virtual_order(ex, vo, vo->shares, vo->price,
					   out_pkts, out_cnt, max_out_pkts);
		} else if (px == vo->price) {
			uint32_t drain = (rem_aggr < vo->queue_ahead) ? rem_aggr : vo->queue_ahead;
			uint32_t fill;

			vo->queue_ahead -= drain;
			rem_aggr -= drain;
			fill = (rem_aggr < vo->shares) ? rem_aggr : vo->shares;
			rem_aggr -= fill;
			fill_virtual_order(ex, vo, fill, vo->price,
					   out_pkts, out_cnt, max_out_pkts);
		}
	}
}

/* Fill resting virtual orders crossed by a newly arriving opposite-side book order. */
static void vorders_on_cross_add(struct itch_exchange *ex, uint8_t add_side,
				 uint32_t add_px, uint32_t add_shares,
				 struct itch_pkt_buf *out_pkts, size_t *out_cnt,
				 size_t max_out_pkts)
{
	uint32_t rem = add_shares;
	size_t i;

	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS && rem > 0; i++) {
		struct itch_virtual_order *vo = &ex->vorders[i];
		bool crosses;

		if (!vo->active || vo->side == add_side)
			continue;
		crosses = (vo->side == 'B' && add_px <= vo->price) ||
			  (vo->side == 'S' && add_px >= vo->price);
		if (crosses) {
			uint32_t fill = (rem < vo->shares) ? rem : vo->shares;

			rem -= fill;
			fill_virtual_order(ex, vo, fill, vo->price,
					   out_pkts, out_cnt, max_out_pkts);
		}
	}
}

/* Advance FIFO queue or fill resting virtual orders on ITCH 'P' non-cross trades. */
static void vorders_on_trade_p(struct itch_exchange *ex, uint32_t trade_px,
			       uint32_t trade_shares, struct itch_pkt_buf *out_pkts,
			       size_t *out_cnt, size_t max_out_pkts)
{
	size_t i;

	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS; i++) {
		struct itch_virtual_order *vo = &ex->vorders[i];
		bool through;

		if (!vo->active)
			continue;
		through = (vo->side == 'B' && trade_px < vo->price) ||
			  (vo->side == 'S' && trade_px > vo->price);
		if (through) {
			vo->queue_ahead = 0;
			fill_virtual_order(ex, vo, vo->shares, vo->price,
					   out_pkts, out_cnt, max_out_pkts);
		} else if (trade_px == vo->price) {
			uint32_t drain = (trade_shares < vo->queue_ahead)
					 ? trade_shares : vo->queue_ahead;
			uint32_t rem = trade_shares - drain;

			vo->queue_ahead -= drain;
			if (vo->queue_ahead == 0 && rem > 0)
				fill_virtual_order(ex, vo, rem, vo->price,
						   out_pkts, out_cnt, max_out_pkts);
		}
	}
}

/* Check whether a parsed ITCH message matches the configured stock locate filter. */
static bool locate_matches(struct itch_order_book *book, const struct itch_parsed_msg *m)
{
	if (m->type == 'S')
		return true;
	if (m->type == 'R') {
		if (book->has_target_stock &&
		    memcmp(m->stock, book->target_stock, ITCH_STOCK_LEN) == 0)
			book->active_locate = m->locate;
		return false;
	}
	return (book->active_locate == 0) || (m->locate == book->active_locate);
}

/* Apply ITCH 'U' (Order Replace) to both the local order book and virtual FIFO queue. */
static void apply_itch_replace(struct itch_exchange *ex, const struct itch_parsed_msg *m,
			       struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			       size_t max_out_pkts)
{
	struct itch_book_order *old = book_lookup_order(&ex->book, m->order_ref);
	uint8_t side;
	uint32_t rem;

	if (old == NULL)
		return;
	side = old->side;
	rem = book_remove_order_shares(&ex->book, old, 0);
	vorders_on_cancel(ex, old, rem);
	book_insert_order(&ex->book, m->new_order_ref, m->locate, side, m->price, m->shares);
	vorders_on_cross_add(ex, side, m->price, m->shares, out_pkts, out_cnt, max_out_pkts);
}

/* Dispatch book and virtual-order updates for a locate-matched ITCH event. */
static void apply_itch_event(struct itch_exchange *ex, const struct itch_parsed_msg *m,
			     struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			     size_t max_out_pkts)
{
	struct itch_book_order *ord;

	switch (m->type) {
	case 'S':
		if (m->event_code == 'M' || m->event_code == 'E')
			ex->book.trading_halted = true;
		else if (m->event_code == 'S' || m->event_code == 'Q')
			ex->book.trading_halted = false;
		break;
	case 'H':
		ex->book.trading_halted = (m->event_code != 'T');
		break;
	case 'A':
	case 'F':
		book_insert_order(&ex->book, m->order_ref, m->locate, m->side, m->price, m->shares);
		vorders_on_cross_add(ex, m->side, m->price, m->shares,
				     out_pkts, out_cnt, max_out_pkts);
		break;
	case 'E':
	case 'C':
		ord = book_lookup_order(&ex->book, m->order_ref);
		if (ord != NULL) {
			uint8_t side = ord->side;
			uint32_t px = ord->price;
			uint32_t exec_sz = book_remove_order_shares(&ex->book, ord, m->shares);

			vorders_on_exec(ex, side, px, exec_sz,
					out_pkts, out_cnt, max_out_pkts);
		}
		break;
	case 'X':
	case 'D':
		ord = book_lookup_order(&ex->book, m->order_ref);
		if (ord != NULL) {
			uint32_t delta = (m->type == 'D') ? 0U : m->shares;
			uint32_t rem = book_remove_order_shares(&ex->book, ord, delta);

			vorders_on_cancel(ex, ord, rem);
		}
		break;
	case 'U':
		apply_itch_replace(ex, m, out_pkts, out_cnt, max_out_pkts);
		break;
	case 'P':
		vorders_on_trade_p(ex, m->price, m->shares, out_pkts, out_cnt, max_out_pkts);
		break;
	default:
		break;
	}
}

/* Process one ITCH 5.0 message, updating the book and emitting any triggered OUCH fills. */
size_t itch_exchange_on_itch_msg(struct itch_exchange *ex, const uint8_t *msg, uint16_t msg_len,
				 struct itch_pkt_buf *out_pkts, size_t max_out_pkts)
{
	struct itch_parsed_msg m;
	size_t out_cnt = 0;

	if (itch_parse_msg(msg, msg_len, &m) != 0)
		return 0;
	ex->book.msg_count++;
	ex->last_itch_ts_ns = m.timestamp_ns;
	if (!locate_matches(&ex->book, &m))
		return 0;
	apply_itch_event(ex, &m, out_pkts, &out_cnt, max_out_pkts);
	return out_cnt;
}

/* Match an aggressive inbound OUCH order against resting opposite-side book levels. */
static uint32_t match_against_book(struct itch_exchange *ex, const uint8_t tok[ITCH_TOKEN_LEN],
				   uint8_t side, uint32_t shares, uint32_t limit_px,
				   struct itch_pkt_buf *out_pkts, size_t *out_cnt,
				   size_t max_out_pkts)
{
	uint32_t rem = shares;

	while (rem > 0) {
		uint32_t opp_px = (side == 'B') ? ex->book.best_ask_px : ex->book.best_bid_px;
		uint32_t opp_sz = (side == 'B') ? ex->book.best_ask_sz : ex->book.best_bid_sz;
		bool marketable = (opp_sz > 0) &&
				  ((side == 'B') ? (limit_px >= opp_px) : (limit_px <= opp_px));
		uint32_t fill;
		uint8_t ouch[OUCH_EXECUTED_LEN];

		if (!marketable)
			break;
		fill = (rem < opp_sz) ? rem : opp_sz;
		book_sub_level_shares(&ex->book, (side == 'B') ? 'S' : 'B', opp_px, fill);
		rem -= fill;
		record_fill_pnl(&ex->stats, side, fill, opp_px);
		build_ouch_executed(ouch, ex->last_itch_ts_ns, tok, fill,
				    opp_px, ++ex->next_match_num);
		emit_soupbin_pkt(ex, 'S', ouch, OUCH_EXECUTED_LEN,
				 out_pkts, out_cnt, max_out_pkts);
	}
	return shares - rem;
}

/* Insert a resting virtual limit order at the tail of the current FIFO level queue. */
static void insert_virtual_order(struct itch_exchange *ex, const uint8_t tok[ITCH_TOKEN_LEN],
				 uint64_t order_ref, uint8_t side, uint32_t shares,
				 uint32_t price, uint32_t tif, const uint8_t stock[ITCH_STOCK_LEN])
{
	size_t i;

	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS; i++) {
		struct itch_virtual_order *vo = &ex->vorders[i];

		if (vo->active)
			continue;
		vo->active = true;
		memcpy(vo->token, tok, ITCH_TOKEN_LEN);
		vo->token_id = itch_parse_token_id(tok);
		vo->order_ref = order_ref;
		vo->entry_arrival_seq = ex->book.next_arrival_seq;
		vo->side = side;
		vo->shares = shares;
		vo->price = price;
		vo->tif = tif;
		memcpy(vo->stock, stock, ITCH_STOCK_LEN);
		vo->queue_ahead = itch_book_shares_at(&ex->book, side, price);
		return;
	}
}

/* Find an active virtual order whose 14-byte token matches tok verbatim. */
static struct itch_virtual_order *find_virtual_order(struct itch_exchange *ex,
						     const uint8_t tok[ITCH_TOKEN_LEN])
{
	size_t i;

	for (i = 0; i < ITCH_MAX_VIRTUAL_ORDERS; i++) {
		if (ex->vorders[i].active &&
		    memcmp(ex->vorders[i].token, tok, ITCH_TOKEN_LEN) == 0)
			return &ex->vorders[i];
	}
	return NULL;
}

/* Handle inbound OUCH 4.2 'O' (Enter Order, 49B) from the FPGA. */
static void handle_ouch_enter(struct itch_exchange *ex, const uint8_t *ouch,
			      struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			      size_t max_out_pkts)
{
	const uint8_t *tok = ouch + 1;
	uint8_t side = ouch[15];
	uint32_t shares = be32_read(ouch + 16);
	const uint8_t *stock = ouch + 20;
	uint32_t price = be32_read(ouch + 28);
	uint32_t tif = be32_read(ouch + 32);
	uint8_t display = ouch[40];
	uint64_t order_ref = ++ex->next_order_ref;
	uint8_t reply_a[OUCH_ACCEPTED_LEN];
	uint32_t filled, rem;

	ex->stats.orders_entered++;
	ex->stats.orders_accepted++;
	build_ouch_accepted(reply_a, ex->last_itch_ts_ns, tok, side, shares,
			    stock, price, tif, display, order_ref);
	emit_soupbin_pkt(ex, 'S', reply_a, OUCH_ACCEPTED_LEN,
			 out_pkts, out_cnt, max_out_pkts);
	if (ex->book.trading_halted || shares == 0 || (side != 'B' && side != 'S')) {
		uint8_t reply_c[OUCH_CANCELED_LEN];

		ex->stats.orders_canceled++;
		build_ouch_canceled(reply_c, ex->last_itch_ts_ns, tok, shares);
		emit_soupbin_pkt(ex, 'S', reply_c, OUCH_CANCELED_LEN,
				 out_pkts, out_cnt, max_out_pkts);
		return;
	}
	filled = match_against_book(ex, tok, side, shares, price,
				    out_pkts, out_cnt, max_out_pkts);
	rem = shares - filled;
	if (rem > 0 && tif == 0) {
		uint8_t reply_c[OUCH_CANCELED_LEN];

		ex->stats.orders_canceled++;
		build_ouch_canceled(reply_c, ex->last_itch_ts_ns, tok, rem);
		emit_soupbin_pkt(ex, 'S', reply_c, OUCH_CANCELED_LEN,
				 out_pkts, out_cnt, max_out_pkts);
	} else if (rem > 0) {
		insert_virtual_order(ex, tok, order_ref, side, rem, price, tif, stock);
	}
}

/* Handle inbound OUCH 4.2 'X' (Cancel Order, 19B) from the FPGA. */
static void handle_ouch_cancel(struct itch_exchange *ex, const uint8_t *ouch,
			       struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			       size_t max_out_pkts)
{
	const uint8_t *orig_tok = ouch + 1;
	uint32_t intended = be32_read(ouch + 15);
	struct itch_virtual_order *vo = find_virtual_order(ex, orig_tok);
	uint8_t reply_c[OUCH_CANCELED_LEN];
	uint32_t dec;

	if (vo == NULL)
		return;
	dec = (intended == 0 || intended >= vo->shares) ? vo->shares : (vo->shares - intended);
	vo->shares -= dec;
	if (vo->shares == 0)
		vo->active = false;
	ex->stats.orders_canceled++;
	build_ouch_canceled(reply_c, ex->last_itch_ts_ns, orig_tok, dec);
	emit_soupbin_pkt(ex, 'S', reply_c, OUCH_CANCELED_LEN,
			 out_pkts, out_cnt, max_out_pkts);
}

/* Increment cancel counter and emit a 28-byte OUCH 'C' frame inside SoupBinTCP 'S'. */
static void emit_ouch_cancel_msg(struct itch_exchange *ex, const uint8_t tok[ITCH_TOKEN_LEN],
				 uint32_t dec_shares, struct itch_pkt_buf *out_pkts,
				 size_t *out_cnt, size_t max_out_pkts)
{
	uint8_t reply_c[OUCH_CANCELED_LEN];

	ex->stats.orders_canceled++;
	build_ouch_canceled(reply_c, ex->last_itch_ts_ns, tok, dec_shares);
	emit_soupbin_pkt(ex, 'S', reply_c, OUCH_CANCELED_LEN,
			 out_pkts, out_cnt, max_out_pkts);
}

/* Settle remaining shares of a marketable/IOC OUCH order via cancel or book rest. */
static void settle_ouch_remainder(struct itch_exchange *ex, const uint8_t tok[ITCH_TOKEN_LEN],
				  uint64_t order_ref, uint8_t side, uint32_t rem,
				  uint32_t price, uint32_t tif,
				  const uint8_t stock[ITCH_STOCK_LEN],
				  struct itch_pkt_buf *out_pkts, size_t *out_cnt,
				  size_t max_out_pkts)
{
	if (rem > 0 && tif == 0)
		emit_ouch_cancel_msg(ex, tok, rem, out_pkts, out_cnt, max_out_pkts);
	else if (rem > 0)
		insert_virtual_order(ex, tok, order_ref, side, rem, price, tif, stock);
}

/* Handle inbound OUCH 4.2 'U' (Replace Order, 47B, including TIF=0 atomic IOC scratch). */
static void handle_ouch_replace(struct itch_exchange *ex, const uint8_t *ouch,
				struct itch_pkt_buf *out_pkts, size_t *out_cnt,
				size_t max_out_pkts)
{
	const uint8_t *orig_tok = ouch + 1, *new_tok = ouch + 15;
	uint32_t shares = be32_read(ouch + 29), price = be32_read(ouch + 33);
	uint32_t tif = be32_read(ouch + 37), filled;
	struct itch_virtual_order *vo = find_virtual_order(ex, orig_tok);
	uint8_t side, stock[ITCH_STOCK_LEN], reply_u[OUCH_REPLACED_LEN];
	uint64_t new_ref;

	if (vo == NULL) {
		emit_ouch_cancel_msg(ex, new_tok, 0U, out_pkts, out_cnt, max_out_pkts);
		return;
	}
	side = vo->side;
	memcpy(stock, vo->stock, ITCH_STOCK_LEN);
	vo->active = false;
	vo->shares = 0;
	new_ref = ++ex->next_order_ref;
	ex->stats.orders_replaced++;
	build_ouch_replaced(reply_u, ex->last_itch_ts_ns, new_tok, side,
			    shares, stock, price, tif, new_ref, orig_tok);
	emit_soupbin_pkt(ex, 'S', reply_u, OUCH_REPLACED_LEN,
			 out_pkts, out_cnt, max_out_pkts);
	filled = match_against_book(ex, new_tok, side, shares, price,
				    out_pkts, out_cnt, max_out_pkts);
	settle_ouch_remainder(ex, new_tok, new_ref, side, shares - filled,
			      price, tif, stock, out_pkts, out_cnt, max_out_pkts);
}

/* Dispatch a single OUCH 4.2 message extracted from a SoupBinTCP frame. */
static void dispatch_ouch_msg(struct itch_exchange *ex, const uint8_t *ouch, size_t len,
			      struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			      size_t max_out_pkts)
{
	if (len == 0)
		return;
	if (ouch[0] == 'O' && len >= OUCH_ENTER_LEN)
		handle_ouch_enter(ex, ouch, out_pkts, out_cnt, max_out_pkts);
	else if (ouch[0] == 'X' && len >= OUCH_CANCEL_LEN)
		handle_ouch_cancel(ex, ouch, out_pkts, out_cnt, max_out_pkts);
	else if (ouch[0] == 'U' && len >= OUCH_REPLACE_LEN)
		handle_ouch_replace(ex, ouch, out_pkts, out_cnt, max_out_pkts);
}

/* Drain complete SoupBinTCP records from ex->rx_stream and dispatch OUCH payloads. */
static void drain_soupbin_stream(struct itch_exchange *ex, struct itch_pkt_buf *out_pkts,
				 size_t *out_cnt, size_t max_out_pkts)
{
	size_t pos = 0;

	while (ex->rx_stream_len - pos >= ITCH_SOUPBIN_HLEN) {
		uint16_t pkt_len = be16_read(ex->rx_stream + pos);
		size_t total = 2U + (size_t)pkt_len;
		uint8_t ptype;

		if (pkt_len == 0) {
			pos += 2U;
			continue;
		}
		if (total > ITCH_RX_STREAM_CAP) {
			pos = ex->rx_stream_len;
			break;
		}
		if (ex->rx_stream_len - pos < total)
			break;
		ptype = ex->rx_stream[pos + 2U];
		if (ptype == 'U' || ptype == 'S')
			dispatch_ouch_msg(ex, ex->rx_stream + pos + 3U, pkt_len - 1U,
					  out_pkts, out_cnt, max_out_pkts);
		else if (ptype == 'H')
			emit_soupbin_pkt(ex, 'R', NULL, 0, out_pkts, out_cnt, max_out_pkts);
		pos += total;
	}
	if (pos > 0) {
		ex->rx_stream_len -= pos;
		if (ex->rx_stream_len > 0)
			memmove(ex->rx_stream, ex->rx_stream + pos, ex->rx_stream_len);
	}
}

/* Build an outbound ARP packet (oper=1 Request or oper=2 Reply) padded to 60 bytes. */
static void build_arp_packet(const uint8_t dst_mac[6], const uint8_t src_mac[6],
			     uint16_t oper, uint32_t spa, const uint8_t tha[6],
			     uint32_t tpa, struct itch_pkt_buf *out_pkt)
{
	uint8_t *arp = out_pkt->data + ITCH_ETH_HLEN;

	memset(out_pkt->data, 0, ITCH_MIN_ETH_LEN);
	write_eth_hdr(out_pkt->data, dst_mac, src_mac, ITCH_ETHERTYPE_ARP);
	be16_write(arp, 1U);
	be16_write(arp + 2, ITCH_ETHERTYPE_IPV4);
	arp[4] = 6U;
	arp[5] = 4U;
	be16_write(arp + 6, oper);
	memcpy(arp + 8, src_mac, 6);
	be32_write(arp + 14, spa);
	memcpy(arp + 18, tha, 6);
	be32_write(arp + 24, tpa);
	out_pkt->len = ITCH_MIN_ETH_LEN;
}

/* Build an outbound ARP request on Port 1 asking for the FPGA's MAC address. */
void itch_build_arp_request(const struct itch_exchange *ex, struct itch_pkt_buf *out_pkt)
{
	static const uint8_t bcast[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
	static const uint8_t zero[6] = {0, 0, 0, 0, 0, 0};

	build_arp_packet(bcast, ex->net.port1_host_mac, 1U, ex->net.port1_host_ip,
			 zero, ex->net.port1_fpga_ip, out_pkt);
}

/* Build an outbound TCP SYN frame on Port 1 to actively initiate the OUCH session. */
void itch_build_tcp_syn(struct itch_exchange *ex, struct itch_pkt_buf *out_pkt)
{
	ex->tcp_established = false;
	ex->peer_seq_valid = false;
	ex->rx_stream_len = 0;
	build_tcp_segment(ex, ITCH_TCP_SYN, NULL, 0, out_pkt);
}

/* Handle an inbound ARP frame on Port 1, learning peer MAC and replying to requests. */
static size_t handle_arp_frame(struct itch_exchange *ex, const uint8_t *frame, size_t len,
			       struct itch_pkt_buf *out_pkts, size_t max_out_pkts)
{
	const uint8_t *arp = frame + ITCH_ETH_HLEN;
	uint16_t oper;
	uint32_t spa, tpa;

	if (len < ITCH_ARP_PKT_LEN)
		return 0;
	if (be16_read(arp) != 1U || be16_read(arp + 2) != ITCH_ETHERTYPE_IPV4 ||
	    arp[4] != 6U || arp[5] != 4U)
		return 0;
	oper = be16_read(arp + 6);
	spa = be32_read(arp + 14);
	tpa = be32_read(arp + 24);
	if (tpa != ex->net.port1_host_ip)
		return 0;
	memcpy(ex->net.port1_fpga_mac, arp + 8, 6);
	ex->net.port1_fpga_ip = spa;
	if (oper == 1U && out_pkts != NULL && max_out_pkts > 0) {
		build_arp_packet(arp + 8, ex->net.port1_host_mac, 2U,
				 ex->net.port1_host_ip, arp + 8, spa, &out_pkts[0]);
		return 1U;
	}
	return 0;
}

/* Append inbound TCP payload bytes to the SoupBinTCP stream and emit ACK/OUCH replies. */
static void handle_tcp_payload(struct itch_exchange *ex, uint32_t seg_seq,
			       const uint8_t *payload, size_t payload_len,
			       struct itch_pkt_buf *out_pkts, size_t *out_cnt,
			       size_t max_out_pkts)
{
	size_t before = *out_cnt;

	if (!ex->peer_seq_valid || seg_seq == ex->fpga_nxt)
		ex->fpga_nxt = seg_seq + (uint32_t)payload_len;
	ex->peer_seq_valid = true;
	ex->tcp_established = true;
	if (ex->rx_stream_len + payload_len > ITCH_RX_STREAM_CAP)
		ex->rx_stream_len = 0;
	if (payload_len <= ITCH_RX_STREAM_CAP) {
		memcpy(ex->rx_stream + ex->rx_stream_len, payload, payload_len);
		ex->rx_stream_len += payload_len;
		drain_soupbin_stream(ex, out_pkts, out_cnt, max_out_pkts);
	}
	if (*out_cnt == before && out_pkts != NULL && *out_cnt < max_out_pkts)
		build_tcp_segment(ex, ITCH_TCP_ACK, NULL, 0, &out_pkts[(*out_cnt)++]);
}

/* Validate IPv4/TCP headers and RFC 1071 checksums, returning TCP header pointer. */
static const uint8_t *validate_tcp_segment(struct itch_exchange *ex, const uint8_t *frame,
					   size_t len, size_t *tcp_hlen_out,
					   size_t *payload_len_out)
{
	const uint8_t *ip = frame + ITCH_ETH_HLEN;
	size_t ip_hlen, ip_tlen, tcp_hlen;
	uint32_t src_ip, dst_ip;
	const uint8_t *tcp;

	if (len < ITCH_ETH_HLEN + ITCH_IPV4_HLEN || (ip[0] >> 4) != 4U)
		return NULL;
	ip_hlen = (size_t)(ip[0] & 0x0FU) * 4U;
	ip_tlen = be16_read(ip + 2);
	if (ip_hlen < ITCH_IPV4_HLEN || ip_tlen < ip_hlen + ITCH_TCP_HLEN ||
	    len < ITCH_ETH_HLEN + ip_tlen || ip[9] != ITCH_IPPROTO_TCP)
		return NULL;
	if (!itch_verify_ipv4_csum(ip, ip_hlen))
		return NULL;
	src_ip = be32_read(ip + 12);
	dst_ip = be32_read(ip + 16);
	tcp = ip + ip_hlen;
	if (!itch_verify_l4_csum(src_ip, dst_ip, ITCH_IPPROTO_TCP, tcp, ip_tlen - ip_hlen))
		return NULL;
	tcp_hlen = (size_t)(tcp[12] >> 4) * 4U;
	if (tcp_hlen < ITCH_TCP_HLEN || ip_tlen < ip_hlen + tcp_hlen)
		return NULL;
	memcpy(ex->net.port1_fpga_mac, frame + 6, 6);
	ex->net.port1_fpga_ip = src_ip;
	ex->net.ouch_fpga_port = be16_read(tcp);
	ex->net.ouch_host_port = be16_read(tcp + 2);
	*tcp_hlen_out = tcp_hlen;
	*payload_len_out = ip_tlen - ip_hlen - tcp_hlen;
	return tcp;
}

/* Handle an inbound IPv4/TCP segment on Port 1 (handshake, SoupBinTCP/OUCH, teardown). */
static size_t handle_tcp_frame(struct itch_exchange *ex, const uint8_t *frame, size_t len,
			       struct itch_pkt_buf *out_pkts, size_t max_out_pkts)
{
	size_t tcp_hlen = 0, payload_len = 0, out_cnt = 0;
	const uint8_t *tcp = validate_tcp_segment(ex, frame, len, &tcp_hlen, &payload_len);
	uint32_t seg_seq;
	uint8_t flags;

	if (tcp == NULL)
		return 0;
	seg_seq = be32_read(tcp + 4);
	flags = tcp[13];
	if (flags & ITCH_TCP_RST) {
		ex->tcp_established = false;
		ex->peer_seq_valid = false;
		ex->rx_stream_len = 0;
		return 0;
	}
	if (flags & ITCH_TCP_SYN) {
		ex->fpga_nxt = seg_seq + 1U;
		ex->peer_seq_valid = true;
		ex->rx_stream_len = 0;
		ex->tcp_established = (flags & ITCH_TCP_ACK) != 0;
		if (out_pkts != NULL && out_cnt < max_out_pkts) {
			uint8_t rflags = ex->tcp_established
					 ? ITCH_TCP_ACK : (uint8_t)(ITCH_TCP_SYN | ITCH_TCP_ACK);
			build_tcp_segment(ex, rflags, NULL, 0, &out_pkts[out_cnt++]);
		}
		return out_cnt;
	}
	if ((flags & ITCH_TCP_ACK) && !ex->tcp_established && ex->peer_seq_valid)
		ex->tcp_established = true;
	if (payload_len > 0)
		handle_tcp_payload(ex, seg_seq, tcp + tcp_hlen, payload_len,
				   out_pkts, &out_cnt, max_out_pkts);
	if (flags & ITCH_TCP_FIN) {
		ex->fpga_nxt += 1U;
		ex->tcp_established = false;
		if (out_pkts != NULL && out_cnt < max_out_pkts)
			build_tcp_segment(ex, (uint8_t)(ITCH_TCP_FIN | ITCH_TCP_ACK),
					  NULL, 0, &out_pkts[out_cnt++]);
	}
	return out_cnt;
}

/* Process an inbound Port 1 Ethernet frame (ARP or IPv4/TCP/SoupBinTCP/OUCH) and build replies. */
size_t itch_exchange_rx_frame(struct itch_exchange *ex, const uint8_t *frame, size_t frame_len,
			      struct itch_pkt_buf *out_pkts, size_t max_out_pkts)
{
	uint16_t ethertype;

	if (ex == NULL || frame == NULL || frame_len < ITCH_ETH_HLEN)
		return 0;
	ethertype = be16_read(frame + 12);
	if (ethertype == ITCH_ETHERTYPE_ARP)
		return handle_arp_frame(ex, frame, frame_len, out_pkts, max_out_pkts);
	if (ethertype == ITCH_ETHERTYPE_IPV4)
		return handle_tcp_frame(ex, frame, frame_len, out_pkts, max_out_pkts);
	return 0;
}

/* Build an Ethernet + IPv4 + UDP + MoldUDP64 frame and advance mold_seq_num. */
int itch_build_moldudp64_pkt(struct itch_exchange *ex, const uint8_t *payload,
			     uint16_t payload_len, uint16_t msg_count,
			     struct itch_pkt_buf *out_pkt)
{
	uint16_t udp_len = (uint16_t)(ITCH_UDP_HLEN + ITCH_MOLDUDP_HLEN + payload_len);
	uint16_t ip_len = (uint16_t)(ITCH_IPV4_HLEN + udp_len);
	uint8_t *ip, *udp, *mold;

	if (ex == NULL || out_pkt == NULL ||
	    (size_t)ITCH_ETH_HLEN + ip_len > ITCH_MAX_FRAME_LEN)
		return -1;
	ip = out_pkt->data + ITCH_ETH_HLEN;
	udp = ip + ITCH_IPV4_HLEN;
	mold = udp + ITCH_UDP_HLEN;

	write_eth_hdr(out_pkt->data, ex->net.port0_dst_mac,
		      ex->net.port0_src_mac, ITCH_ETHERTYPE_IPV4);
	write_ipv4_hdr(ip, ip_len, ++ex->ipv4_id, ITCH_IPPROTO_UDP,
		       ex->net.port0_src_ip, ex->net.port0_dst_ip);
	be16_write(udp, ex->net.moldudp_src_port);
	be16_write(udp + 2, ex->net.moldudp_dst_port);
	be16_write(udp + 4, udp_len);
	be16_write(udp + 6, 0);

	memcpy(mold, ex->net.session, ITCH_SESSION_LEN);
	be64_write(mold + 10, ex->mold_seq_num);
	be16_write(mold + 18, msg_count);
	if (payload_len > 0 && payload != NULL)
		memcpy(mold + ITCH_MOLDUDP_HLEN, payload, payload_len);

	be16_write(udp + 6, itch_l4_checksum(ex->net.port0_src_ip, ex->net.port0_dst_ip,
					     ITCH_IPPROTO_UDP, udp, udp_len));
	out_pkt->len = (uint16_t)(ITCH_ETH_HLEN + ip_len);
	if (msg_count > 0 && msg_count < 0xFFFFU)
		ex->mold_seq_num += msg_count;
	return 0;
}

/* Count and validate [u16 BE len][ITCH msg] records inside a loaded buffer. */
static int validate_dataset_records(const uint8_t *buf, size_t size, uint64_t *count_out)
{
	size_t off = 0;
	uint64_t cnt = 0;

	while (off < size) {
		uint16_t mlen;

		if (size - off < 2U)
			return -1;
		mlen = be16_read(buf + off);
		if (mlen == 0 || size - off - 2U < mlen)
			return -1;
		off += 2U + (size_t)mlen;
		cnt++;
	}
	*count_out = cnt;
	return 0;
}

/* Load and validate a length-prefixed binary ITCH 5.0 dataset from disk. */
int itch_dataset_load(struct itch_dataset *ds, const char *path)
{
	FILE *fp;
	long fsz;
	uint8_t *buf;

	if (ds == NULL || path == NULL)
		return -1;
	memset(ds, 0, sizeof(*ds));
	fp = fopen(path, "rb");
	if (fp == NULL)
		return -1;
	if (fseek(fp, 0, SEEK_END) != 0 || (fsz = ftell(fp)) < 0 || fseek(fp, 0, SEEK_SET) != 0) {
		fclose(fp);
		return -1;
	}
	buf = (uint8_t *)malloc((size_t)fsz > 0 ? (size_t)fsz : 1U);
	if (buf == NULL || ((size_t)fsz > 0 && fread(buf, 1, (size_t)fsz, fp) != (size_t)fsz)) {
		free(buf);
		fclose(fp);
		return -1;
	}
	fclose(fp);
	if (validate_dataset_records(buf, (size_t)fsz, &ds->record_count) != 0) {
		free(buf);
		return -1;
	}
	ds->data = buf;
	ds->size = (size_t)fsz;
	return 0;
}

/* Release memory owned by a loaded ITCH 5.0 dataset. */
void itch_dataset_unload(struct itch_dataset *ds)
{
	if (ds == NULL)
		return;
	free(ds->data);
	memset(ds, 0, sizeof(*ds));
}

/* Rewind a loaded ITCH 5.0 dataset back to its first record. */
void itch_dataset_rewind(struct itch_dataset *ds)
{
	if (ds != NULL)
		ds->offset = 0;
}

/* Read the next [u16 BE len][ITCH msg] record from a loaded dataset. */
bool itch_dataset_next(struct itch_dataset *ds, const uint8_t **msg_out, uint16_t *len_out)
{
	uint16_t mlen;

	if (ds == NULL || ds->data == NULL || ds->size - ds->offset < 2U)
		return false;
	mlen = be16_read(ds->data + ds->offset);
	if (mlen == 0 || ds->size - ds->offset - 2U < mlen)
		return false;
	*msg_out = ds->data + ds->offset + 2U;
	*len_out = mlen;
	ds->offset += 2U + (size_t)mlen;
	return true;
}

/* Pack up to max_msgs ITCH records into one MoldUDP64 frame while updating the exchange. */
size_t itch_pack_next_moldudp64(struct itch_exchange *ex, struct itch_dataset *ds,
				uint16_t max_udp_payload, uint16_t max_msgs,
				struct itch_pkt_buf *mold_pkt,
				struct itch_pkt_buf *ouch_pkts, size_t *ouch_cnt,
				size_t max_ouch_pkts, uint64_t *first_ts_ns)
{
	uint8_t payload[ITCH_MAX_FRAME_LEN];
	uint16_t pay_len = 0, msg_cnt = 0;
	uint16_t cap = (max_udp_payload > ITCH_MOLDUDP_HLEN)
		       ? (uint16_t)(max_udp_payload - ITCH_MOLDUDP_HLEN) : 1380U;

	if (ouch_cnt != NULL)
		*ouch_cnt = 0;
	while (msg_cnt < max_msgs && ds->size - ds->offset >= 2U) {
		uint16_t mlen = be16_read(ds->data + ds->offset);
		const uint8_t *msg;

		if (mlen == 0 || ds->size - ds->offset - 2U < mlen)
			break;
		if (msg_cnt > 0 && (size_t)pay_len + 2U + mlen > cap)
			break;
		if ((size_t)pay_len + 2U + mlen > sizeof(payload))
			break;
		itch_dataset_next(ds, &msg, &mlen);
		if (msg_cnt == 0 && first_ts_ns != NULL && mlen >= 11U)
			*first_ts_ns = be48_read(msg + 5);
		be16_write(payload + pay_len, mlen);
		memcpy(payload + pay_len + 2U, msg, mlen);
		pay_len = (uint16_t)(pay_len + 2U + mlen);
		msg_cnt++;
		if (ouch_pkts != NULL && ouch_cnt != NULL && *ouch_cnt < max_ouch_pkts) {
			*ouch_cnt += itch_exchange_on_itch_msg(ex, msg, mlen,
							       ouch_pkts + *ouch_cnt,
							       max_ouch_pkts - *ouch_cnt);
		} else {
			itch_exchange_on_itch_msg(ex, msg, mlen, NULL, 0);
		}
	}
	if (msg_cnt == 0)
		return 0;
	if (itch_build_moldudp64_pkt(ex, payload, pay_len, msg_cnt, mold_pkt) != 0)
		return 0;
	return msg_cnt;
}

/* Populate default MAC, IPv4, UDP, TCP, and MoldUDP64 session parameters. */
void itch_default_net_cfg(struct itch_net_cfg *cfg)
{
	static const uint8_t p0_src[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x10};
	static const uint8_t p0_dst[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01};
	static const uint8_t p1_hst[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x20};
	static const uint8_t p1_fpg[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x02};

	memset(cfg, 0, sizeof(*cfg));
	memcpy(cfg->port0_src_mac, p0_src, 6);
	memcpy(cfg->port0_dst_mac, p0_dst, 6);
	cfg->port0_src_ip = 0x0A000001U;
	cfg->port0_dst_ip = 0x0A000002U;
	cfg->moldudp_src_port = ITCH_DEFAULT_UDP_SRC_PORT;
	cfg->moldudp_dst_port = ITCH_DEFAULT_UDP_DST_PORT;
	memcpy(cfg->session, "SOCETHFT01", ITCH_SESSION_LEN);

	memcpy(cfg->port1_host_mac, p1_hst, 6);
	memcpy(cfg->port1_fpga_mac, p1_fpg, 6);
	cfg->port1_host_ip = 0x0A000101U;
	cfg->port1_fpga_ip = 0x0A000102U;
	cfg->ouch_host_port = ITCH_DEFAULT_OUCH_HOST_PORT;
	cfg->ouch_fpga_port = ITCH_DEFAULT_OUCH_FPGA_PORT;
}

/* Initialize an exchange instance in place with optional network configuration. */
void itch_exchange_init(struct itch_exchange *ex, const struct itch_net_cfg *cfg)
{
	memset(ex, 0, sizeof(*ex));
	if (cfg != NULL)
		ex->net = *cfg;
	else
		itch_default_net_cfg(&ex->net);
	ex->mold_seq_num = 1ULL;
	ex->next_order_ref = 1000000000ULL;
	ex->next_match_num = 5000000000ULL;
	ex->host_seq = 0x10000000U;
}

/* Allocate and initialize a heap-backed exchange instance. */
struct itch_exchange *itch_exchange_create(const struct itch_net_cfg *cfg)
{
	struct itch_exchange *ex = (struct itch_exchange *)calloc(1, sizeof(*ex));

	if (ex != NULL)
		itch_exchange_init(ex, cfg);
	return ex;
}

/* Free a heap-backed exchange instance created with itch_exchange_create. */
void itch_exchange_destroy(struct itch_exchange *ex)
{
	free(ex);
}

/* Configure optional target stock ticker (space-padded up to 8 chars) and locate filter. */
void itch_exchange_set_target(struct itch_exchange *ex, const char *ticker, uint16_t locate)
{
	size_t i, len;

	ex->book.target_locate = locate;
	ex->book.active_locate = locate;
	if (ticker == NULL || ticker[0] == '\0') {
		ex->book.has_target_stock = false;
		memset(ex->book.target_stock, ' ', ITCH_STOCK_LEN);
		return;
	}
	len = strlen(ticker);
	for (i = 0; i < ITCH_STOCK_LEN; i++)
		ex->book.target_stock[i] = (i < len) ? (uint8_t)ticker[i] : (uint8_t)' ';
	ex->book.has_target_stock = true;
}

/* Record one tick-to-trade latency sample in nanoseconds. */
void itch_exchange_record_latency(struct itch_exchange *ex, uint64_t latency_ns)
{
	struct itch_latency_stats *lat = &ex->latency;

	if (lat->samples == 0 || latency_ns < lat->min_ns)
		lat->min_ns = latency_ns;
	if (lat->samples == 0 || latency_ns > lat->max_ns)
		lat->max_ns = latency_ns;
	lat->sum_ns += latency_ns;
	lat->samples++;
}
