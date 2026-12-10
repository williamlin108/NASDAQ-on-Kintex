/*
 * Simulated exchange for the FPGA's own orders. Same rules as fpga/tb/tb_ouch_model.sv,
 * which the FPGA was verified against (docs/protocol.md, "Exchange behaviour"):
 *   Enter  -> Accepted + an injected ITCH 'A' for our order (queue-ahead snapshot taken)
 *   Fill   -> injected ITCH 'E' for the whole remaining order + OUCH Executed, when the
 *             queue ahead is used up and our price trades, a trade is priced through ours,
 *             or an order on the other side crosses ours
 *   Cancel -> injected ITCH 'D' + OUCH Canceled (ignored if the order already filled)
 * The exchange only decides; the caller sends the actions it queues, in order.
 */
#ifndef EXCHANGE_H
#define EXCHANGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "wire.h"

#define EX_REF_BASE	0xF000000000000000ULL	/* far above any real ITCH order reference */
#define EX_MATCH_BASE	0xF000000000000000ULL
#define EX_MAX_ACTIONS	8U

/* What the caller must do next. */
enum ex_act_kind {
	EX_INJECT,	/* put msg into the ITCH stream (SFP 1) before the current record */
	EX_REPLY	/* send msg to the FPGA as OUCH (SFP 2) once the injection was sent */
};

/* One queued action, with the order details for logging. */
struct ex_action {
	uint8_t kind;
	uint16_t len;
	uint8_t msg[OUCH_ACCEPTED_LEN];
	uint32_t token;
	uint8_t side;		/* 'B' or 'S' */
	uint32_t qty;
	uint32_t price;
};

/* Order reference -> resting order (open addressing, linear probing). */
struct ex_slot {
	uint64_t ref;
	uint32_t shares;
	uint32_t price;
	uint8_t side;		/* 1 = buy */
	uint8_t used;
};

/* A hash table of resting orders. */
struct ex_map {
	struct ex_slot *slot;
	size_t mask;
	size_t count;
};

/* Running totals of the FPGA's trading at the simulated exchange. */
struct ex_stats {
	uint64_t enters;
	uint64_t cancels;
	uint64_t cancels_ignored;
	uint64_t fills;
	uint64_t filled_shares;
	int64_t position;	/* shares, + long */
	int64_t cash_px4;	/* sum of sell value - buy value, price units (1e-4 $) x shares */
};

/* The exchange state. */
struct exchange {
	uint8_t stock[ITCH_STOCK_LEN];
	uint16_t locate;
	bool locate_valid;
	uint64_t last_ts;
	uint64_t next_ref;
	uint64_t next_match;
	struct ex_map book;
	struct ex_map ahead;
	bool live;		/* our order rests at the exchange */
	uint32_t token;
	uint64_t ref;
	bool buy;
	uint32_t price;
	uint32_t rem;
	struct ex_action act[EX_MAX_ACTIONS];
	unsigned int n_act;
	struct ex_stats st;
};

/* Set up an exchange for one ticker; returns 0 or -1 when out of memory. */
int ex_init(struct exchange *ex, const char *ticker);

/* Free the exchange's tables. */
void ex_free(struct exchange *ex);

/* Forget the book and our order (new replay); keeps the totals unless clear_stats. */
void ex_reset(struct exchange *ex, bool clear_stats);

/* Show the exchange the next replayed record before it is sent; may queue actions. */
void ex_on_record(struct exchange *ex, const uint8_t *msg, uint16_t len);

/* Handle an OUCH request from the FPGA; may queue actions. */
void ex_on_request(struct exchange *ex, const struct ouch_req *rq);

/* Remove and return the queued actions (count in *n); valid until the next call. */
const struct ex_action *ex_take_actions(struct exchange *ex, unsigned int *n);

#endif /* EXCHANGE_H */
