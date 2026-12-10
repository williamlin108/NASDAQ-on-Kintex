/*
 * Simulated exchange for the FPGA's own orders; the rules mirror fpga/tb/tb_ouch_model.sv.
 */
#include "exchange.h"

#include <stdlib.h>
#include <string.h>

#define BOOK_INIT	(1U << 16)
#define AHEAD_INIT	(1U << 8)

/* Hash an order reference to a slot index. */
static size_t map_hash(const struct ex_map *m, uint64_t ref)
{
	return (size_t)((ref * 0x9E3779B97F4A7C15ULL) >> 20) & m->mask;
}

/* Allocate an empty table with cap slots (a power of two); returns 0 or -1. */
static int map_alloc(struct ex_map *m, size_t cap)
{
	m->slot = calloc(cap, sizeof(*m->slot));
	m->mask = cap - 1;
	m->count = 0;
	return m->slot ? 0 : -1;
}

/* Find the slot holding ref, or NULL. */
static struct ex_slot *map_find(struct ex_map *m, uint64_t ref)
{
	size_t i = map_hash(m, ref);

	while (m->slot[i].used) {
		if (m->slot[i].ref == ref)
			return &m->slot[i];
		i = (i + 1) & m->mask;
	}
	return NULL;
}

/* Insert or overwrite ref without growing the table. */
static void map_put_nogrow(struct ex_map *m, const struct ex_slot *v)
{
	size_t i = map_hash(m, v->ref);

	while (m->slot[i].used && m->slot[i].ref != v->ref)
		i = (i + 1) & m->mask;
	if (!m->slot[i].used)
		m->count++;
	m->slot[i] = *v;
	m->slot[i].used = 1;
}

/* Insert or overwrite ref, doubling the table when half full; returns 0 or -1. */
static int map_put(struct ex_map *m, const struct ex_slot *v)
{
	if ((m->count + 1) * 2 > m->mask + 1) {
		struct ex_map big;
		size_t i;

		if (map_alloc(&big, (m->mask + 1) * 2) != 0)
			return -1;
		for (i = 0; i <= m->mask; i++)
			if (m->slot[i].used)
				map_put_nogrow(&big, &m->slot[i]);
		free(m->slot);
		*m = big;
	}
	map_put_nogrow(m, v);
	return 0;
}

/* Delete a slot found by map_find, shifting later entries back so lookups keep working. */
static void map_del(struct ex_map *m, struct ex_slot *s)
{
	size_t hole = (size_t)(s - m->slot), i = hole;

	m->slot[hole].used = 0;
	m->count--;
	for (;;) {
		size_t home;

		i = (i + 1) & m->mask;
		if (!m->slot[i].used)
			return;
		home = map_hash(m, m->slot[i].ref);
		/* move the entry only if the hole lies between its home slot and it */
		if (((i - home) & m->mask) >= ((i - hole) & m->mask)) {
			m->slot[hole] = m->slot[i];
			m->slot[i].used = 0;
			hole = i;
		}
	}
}

/* Remove every entry, keeping the allocation. */
static void map_clear(struct ex_map *m)
{
	memset(m->slot, 0, (m->mask + 1) * sizeof(*m->slot));
	m->count = 0;
}

/* Queue one action. */
static void push_action(struct exchange *ex, uint8_t kind, const uint8_t *msg, uint16_t len,
			uint32_t qty)
{
	struct ex_action *a;

	if (ex->n_act >= EX_MAX_ACTIONS)
		return;	/* cannot happen: one call queues at most 2 */
	a = &ex->act[ex->n_act++];
	a->kind = kind;
	a->len = len;
	memcpy(a->msg, msg, len);
	a->token = ex->token;
	a->side = ex->buy ? 'B' : 'S';
	a->qty = qty;
	a->price = ex->price;
}

/* Fill all our remaining shares: inject the ITCH E, then answer Executed. */
static void fill_all(struct exchange *ex)
{
	uint8_t m[OUCH_ACCEPTED_LEN];
	uint64_t match = ex->next_match++;
	uint16_t n;
	int64_t value = (int64_t)ex->rem * ex->price;

	n = itch_build_exec(m, ex->locate, ex->last_ts, ex->ref, ex->rem, match);
	push_action(ex, EX_INJECT, m, n, ex->rem);
	n = ouch_build_executed(m, ex->last_ts, ex->token, ex->rem, ex->price, match);
	push_action(ex, EX_REPLY, m, n, ex->rem);
	ex->st.fills++;
	ex->st.filled_shares += ex->rem;
	ex->st.position += ex->buy ? (int64_t)ex->rem : -(int64_t)ex->rem;
	ex->st.cash_px4 += ex->buy ? -value : value;
	ex->live = false;
	ex->rem = 0;
}

/* Shrink the queue-ahead entry for ref by n shares (all when n is 0). */
static void shrink_ahead(struct exchange *ex, uint64_t ref, uint32_t n)
{
	struct ex_slot *s = map_find(&ex->ahead, ref);

	if (s == NULL)
		return;
	if (n == 0 || s->shares <= n)
		map_del(&ex->ahead, s);
	else
		s->shares -= n;
}

/* True when a price on our side is priced through ours (buy: lower, sell: higher). */
static bool through(const struct exchange *ex, uint32_t p)
{
	return ex->buy ? (p < ex->price) : (p > ex->price);
}

/* True when an order at price p on the other side would trade with ours. */
static bool crosses(const struct exchange *ex, uint32_t p)
{
	return ex->buy ? (p <= ex->price) : (p >= ex->price);
}

/* Apply the fill rules for an execution or cancel-with-price of resting order ref. */
static void check_exec(struct exchange *ex, uint64_t ref, uint32_t n)
{
	struct ex_slot *o = map_find(&ex->book, ref);

	if (o == NULL || (o->side != 0) != ex->buy)
		return;
	if (o->price == ex->price) {
		if (map_find(&ex->ahead, ref) != NULL)
			shrink_ahead(ex, ref, n);
		else
			fill_all(ex);	/* the queue ahead of us is used up */
	} else if (through(ex, o->price)) {
		fill_all(ex);
	}
}

/* Apply the fill model to one record, before the book update. */
static void check_fill(struct exchange *ex, const uint8_t *b, uint16_t len)
{
	uint64_t r = ben(b + 11, 8);
	struct ex_slot *o;

	switch (b[0]) {
	case 'E':
	case 'C':
		if (len >= 23)
			check_exec(ex, r, be32(b + 19));
		break;
	case 'P':
		if (len >= 36 && (b[19] == 'B') == ex->buy && through(ex, be32(b + 32)))
			fill_all(ex);
		break;
	case 'A':
	case 'F':
		if (len >= 36 && (b[19] == 'B') != ex->buy && crosses(ex, be32(b + 32)))
			fill_all(ex);
		break;
	case 'U':
		shrink_ahead(ex, r, 0);
		o = map_find(&ex->book, r);
		if (len >= 35 && o != NULL && (o->side != 0) != ex->buy && crosses(ex, be32(b + 31)))
			fill_all(ex);
		break;
	case 'X':
		if (len >= 23)
			shrink_ahead(ex, r, be32(b + 19));
		break;
	case 'D':
		shrink_ahead(ex, r, 0);
		break;
	default:
		break;
	}
}

/* Reduce resting order ref by n shares, deleting it when none are left. */
static void book_reduce(struct exchange *ex, uint64_t ref, uint32_t n)
{
	struct ex_slot *o = map_find(&ex->book, ref);

	if (o == NULL)
		return;
	if (o->shares <= n)
		map_del(&ex->book, o);
	else
		o->shares -= n;
}

/* Replace order ref by new_ref with new shares and price (ITCH 'U'). */
static void book_replace(struct exchange *ex, const uint8_t *b)
{
	struct ex_slot *o = map_find(&ex->book, ben(b + 11, 8));
	struct ex_slot n;

	if (o == NULL)
		return;
	n = *o;
	map_del(&ex->book, o);
	n.ref = ben(b + 19, 8);
	n.shares = be32(b + 27);
	n.price = be32(b + 31);
	(void)map_put(&ex->book, &n);
}

/* Apply one record to the exchange's own book. */
static void update_book(struct exchange *ex, const uint8_t *b, uint16_t len)
{
	struct ex_slot o;

	switch (b[0]) {
	case 'A':
	case 'F':
		if (len < 36)
			return;
		memset(&o, 0, sizeof(o));
		o.ref = ben(b + 11, 8);
		o.side = b[19] == 'B';
		o.shares = be32(b + 20);
		o.price = be32(b + 32);
		/* out of memory only loses book accuracy, never crashes */
		(void)map_put(&ex->book, &o);
		break;
	case 'E':
	case 'C':
	case 'X':
		if (len >= 23)
			book_reduce(ex, ben(b + 11, 8), be32(b + 19));
		break;
	case 'D':
		book_reduce(ex, ben(b + 11, 8), UINT32_MAX);
		break;
	case 'U':
		if (len >= 35)
			book_replace(ex, b);
		break;
	default:
		break;
	}
}

/* Set up an exchange for one ticker; returns 0 or -1 when out of memory. */
int ex_init(struct exchange *ex, const char *ticker)
{
	memset(ex, 0, sizeof(*ex));
	wire_stock(ex->stock, ticker);
	if (map_alloc(&ex->book, BOOK_INIT) != 0 || map_alloc(&ex->ahead, AHEAD_INIT) != 0) {
		ex_free(ex);
		return -1;
	}
	ex_reset(ex, true);
	return 0;
}

/* Free the exchange's tables. */
void ex_free(struct exchange *ex)
{
	free(ex->book.slot);
	free(ex->ahead.slot);
	ex->book.slot = NULL;
	ex->ahead.slot = NULL;
}

/* Forget the book and our order (new replay); keeps the totals unless clear_stats. */
void ex_reset(struct exchange *ex, bool clear_stats)
{
	map_clear(&ex->book);
	map_clear(&ex->ahead);
	ex->locate_valid = false;
	ex->last_ts = 0;
	ex->next_ref = EX_REF_BASE;
	ex->next_match = EX_MATCH_BASE;
	ex->live = false;
	ex->rem = 0;
	ex->n_act = 0;
	if (clear_stats)
		memset(&ex->st, 0, sizeof(ex->st));
}

/* Show the exchange the next replayed record before it is sent; may queue actions. */
void ex_on_record(struct exchange *ex, const uint8_t *msg, uint16_t len)
{
	if (len < 11)
		return;
	ex->last_ts = ben(msg + 5, 6);
	if (msg[0] == 'R' && len >= 19 && !ex->locate_valid &&
	    memcmp(msg + 11, ex->stock, ITCH_STOCK_LEN) == 0) {
		ex->locate = be16(msg + 1);
		ex->locate_valid = true;
	}
	if (!ex->locate_valid || be16(msg + 1) != ex->locate || msg[0] == 'S')
		return;
	if (ex->live)
		check_fill(ex, msg, len);
	update_book(ex, msg, len);
}

/* Start a new order: fresh ref, queue-ahead snapshot, injected A and the Accepted. */
static void do_enter(struct exchange *ex, const struct ouch_req *rq)
{
	uint8_t m[OUCH_ACCEPTED_LEN];
	uint16_t n;
	size_t i;

	ex->token = rq->token;
	ex->ref = ex->next_ref++;
	ex->buy = rq->side == 'B';
	ex->price = rq->price;
	ex->rem = rq->qty;
	map_clear(&ex->ahead);
	for (i = 0; i <= ex->book.mask; i++) {
		const struct ex_slot *o = &ex->book.slot[i];

		if (o->used && (o->side != 0) == ex->buy && o->price == ex->price)
			(void)map_put(&ex->ahead, o);
	}
	n = itch_build_add(m, ex->locate, ex->last_ts, ex->ref, rq->side, rq->qty, ex->stock,
			   rq->price);
	push_action(ex, EX_INJECT, m, n, rq->qty);
	n = ouch_build_accepted(m, ex->last_ts, rq, ex->ref);
	push_action(ex, EX_REPLY, m, n, rq->qty);
	ex->live = rq->qty != 0;
	ex->st.enters++;
}

/* Cancel our order if it still has shares at the exchange. */
static void do_cancel(struct exchange *ex, const struct ouch_req *rq)
{
	uint8_t m[OUCH_ACCEPTED_LEN];
	uint32_t rem = ex->rem;
	uint16_t n;

	if (!ex->live || rq->token != ex->token || ex->rem == 0) {
		ex->st.cancels_ignored++;
		return;
	}
	n = itch_build_delete(m, ex->locate, ex->last_ts, ex->ref);
	push_action(ex, EX_INJECT, m, n, rem);
	n = ouch_build_canceled(m, ex->last_ts, ex->token, rem);
	push_action(ex, EX_REPLY, m, n, rem);
	ex->live = false;
	ex->rem = 0;
	ex->st.cancels++;
}

/* Handle an OUCH request from the FPGA; may queue actions. */
void ex_on_request(struct exchange *ex, const struct ouch_req *rq)
{
	if (rq->type == 'O')
		do_enter(ex, rq);
	else if (rq->type == 'X')
		do_cancel(ex, rq);
}

/* Remove and return the queued actions (count in *n); valid until the next call. */
const struct ex_action *ex_take_actions(struct exchange *ex, unsigned int *n)
{
	*n = ex->n_act;
	ex->n_act = 0;
	return ex->act;
}
