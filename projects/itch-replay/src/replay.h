/*
 * The replay engine: streams a loaded ITCH file to the FPGA as MoldUDP64 (port 0, SFP 1),
 * runs the simulated exchange for the FPGA's OUCH orders (port 1, SFP 2), reads the FPGA's
 * telemetry, and reports everything as JSON lines (one event per line) for the dashboard.
 * No DPDK here: the NIC is reached through struct replay_io, so tests can fake it.
 */
#ifndef REPLAY_H
#define REPLAY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "exchange.h"
#include "itch_file.h"
#include "wire.h"

#define REPLAY_PORT_ITCH	0
#define REPLAY_PORT_OUCH	1
#define REPLAY_MAX_REPLIES	16U
/*
 * At most this many messages the FPGA keeps (S, R, our stock) go in one packet. Re-aligning
 * each kept message can leave a few bytes of backlog in udp_mold_parser's 128-byte queue;
 * 12 is the most that never overruns, even for back-to-back packets of H messages at line
 * rate (tb_udp_mold_parser line_rate_test; 14 overrun). msg_fifo behind the parser absorbs
 * the tracker's stalls, so this is the only per-packet limit. Other stocks do not count.
 */
#define REPLAY_FPGA_KEEP_MAX	12U
#define REPLAY_PATH_LEN		512U

/* Calls one received frame to the replay engine. */
typedef void (*replay_frame_fn)(void *arg, const uint8_t *frame, uint16_t len);

/* How the engine reaches the NIC and the clock. */
struct replay_io {
	void *ctx;
	/* Send one frame on REPLAY_PORT_ITCH or REPLAY_PORT_OUCH; returns 0 or -1. */
	int (*tx)(void *ctx, int port, const uint8_t *frame, uint16_t len);
	/* Receive one burst from the OUCH port, calling on_frame for each frame. */
	void (*rx)(void *ctx, replay_frame_fn on_frame, void *arg);
	/* Monotonic time in nanoseconds. */
	uint64_t (*now_ns)(void *ctx);
};

/* Receives one JSON event line (no newline). */
typedef void (*replay_emit_fn)(void *ctx, const char *line);

/* Settings; replay_default_cfg fills them in. */
struct replay_cfg {
	struct wire_addr host_itch;	/* port 0 MAC + host IP */
	struct wire_addr host_ouch;	/* port 1 MAC + host IP */
	struct wire_addr fpga;
	char ticker[ITCH_STOCK_LEN + 1];
	char session[MOLD_SESSION_LEN];
	uint16_t max_msgs;		/* ITCH messages per MoldUDP64 packet */
	double speed;			/* 1.0 = real time, 0 = as fast as possible */
	uint32_t max_pps;		/* cap on ITCH packets per second, 0 = none */
	uint64_t open_ts;		/* inject an opening cross at this ITCH time (ns), 0 = off */
	uint64_t start_ts;		/* load only from this ITCH time (ns; S and R kept), 0 = all */
	bool whole_market;		/* load every stock, not only the ticker (FPGA pre-filters) */
	uint64_t drain_ns;		/* gap between an injected message and its OUCH answer */
	bool exchange_on;		/* answer the FPGA's orders */
	bool reset_on_start;		/* send RESET to the FPGA before each replay */
	uint32_t itch_events_per_tick;	/* ITCH records shown to the dashboard per 100 ms */
};

/* Totals since the replay started. */
struct replay_counters {
	uint64_t itch_msgs;
	uint64_t itch_pkts;
	uint64_t itch_bytes;
	uint64_t injected;
	uint64_t ouch_rx;
	uint64_t ouch_tx;
	uint64_t telem_rx;
	uint64_t ctrl_tx;
	uint64_t rx_other;
	uint64_t tx_fail;
	uint64_t events_skipped;
	uint64_t lat_samples;
	uint64_t lat_min_ns;
	uint64_t lat_max_ns;
	uint64_t lat_sum_ns;
};

enum replay_state { RP_EMPTY, RP_READY, RP_RUNNING, RP_PAUSED, RP_DONE };

/* The engine. */
struct replay {
	struct replay_cfg cfg;
	struct replay_io io;
	replay_emit_fn emit;
	void *emit_ctx;
	enum replay_state state;
	struct itch_buf buf;
	char path[REPLAY_PATH_LEN];
	size_t off;
	uint64_t rec;
	uint64_t mold_seq;
	struct exchange ex;
	bool base_valid;
	uint64_t base_ts;
	uint64_t base_ns;
	uint64_t cur_ts;
	struct ex_action replies[REPLAY_MAX_REPLIES];
	unsigned int n_replies;
	uint64_t reply_at;
	uint64_t hold_until;
	uint64_t next_pkt_ns;
	bool open_sent;
	bool open_auto;		/* cfg.open_ts was picked by the last load's start time */
	uint64_t last_itch_tx_ns;
	bool lat_armed;
	uint64_t next_hello_ns;
	uint64_t next_tick_ns;
	uint64_t tick_msgs;
	uint32_t sample_budget;
	uint32_t telem_budget;
	uint16_t ip_id;
	struct replay_counters c;
};

/* Fill cfg with the defaults from docs/protocol.md (ticker QQQ, real-time speed). */
void replay_default_cfg(struct replay_cfg *cfg);

/* Set up the engine; returns 0 or -1 when out of memory. */
int replay_init(struct replay *r, const struct replay_cfg *cfg, const struct replay_io *io,
		replay_emit_fn emit, void *emit_ctx);

/* Free the engine's memory. */
void replay_free(struct replay *r);

/* Load (and filter to the ticker) an ITCH file; returns 0 or -1 (an error event is emitted). */
int replay_load(struct replay *r, const char *path, const char *ticker);

/* Start the loaded file from the beginning (resets the FPGA first if configured). */
int replay_start(struct replay *r);

/* Pause or resume the stream; the exchange keeps answering while paused. */
void replay_pause(struct replay *r, bool pause);

/* Stop the stream and rewind to the start. */
void replay_stop(struct replay *r);

/* Change the replay speed (1.0 = real time, 0 = as fast as possible). */
void replay_set_speed(struct replay *r, double speed);

/* Send a control frame (CTRL_HELLO, CTRL_RESET, CTRL_TRADE) to the FPGA. */
void replay_ctrl(struct replay *r, uint8_t cmd, uint8_t arg);

/* Do one step of work: receive, answer, send the next packet when due, report stats. */
void replay_poll(struct replay *r);

/* Emit a stats event now. */
void replay_emit_stats(struct replay *r);

/* Run one JSON command line (docs/protocol.md "Control API"); returns 0 or -1. */
int replay_command(struct replay *r, const char *line);

#endif /* REPLAY_H */
