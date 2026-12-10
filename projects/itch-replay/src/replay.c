/*
 * The replay engine: ITCH out on port 0, the simulated exchange and telemetry on port 1,
 * JSON events for the dashboard. Event formats are listed in docs/protocol.md.
 */
#include "replay.h"
#include "jsonl.h"

#include <inttypes.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define EVT_LEN		768U
#define TICK_NS		100000000ULL	/* stats and sampling period: 100 ms */
#define HELLO_NS	1000000000ULL	/* HELLO period, so a reprogrammed FPGA relearns us */
#define RESET_HOLD_NS	50000000ULL	/* pause after RESET while the FPGA clears its tables (16384 cycles: 0.1 ms on the board, ~19 ms in vfpga) */
#define TELEM_PER_TICK	1000U
#define OPEN_0930_NS	34200000000000ULL	/* 09:30:00, the Nasdaq open */
#define START_OPEN_DELAY_NS	300000000000ULL	/* --start-at: open trading 5 minutes later */

static const char *const state_names[] = { "empty", "ready", "running", "paused", "done" };

/* Format and send one JSON event line. */
static void emitf(struct replay *r, const char *fmt, ...) __attribute__((format(printf, 2, 3)));

/* Format and send one JSON event line. */
static void emitf(struct replay *r, const char *fmt, ...)
{
	char line[EVT_LEN];
	va_list ap;

	if (r->emit == NULL)
		return;
	va_start(ap, fmt);
	vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	r->emit(r->emit_ctx, line);
}

/* Emit a command reply event. */
static void emit_reply(struct replay *r, const char *cmd, const char *err)
{
	char e[256];

	if (err == NULL) {
		emitf(r, "{\"ev\":\"reply\",\"cmd\":\"%s\",\"ok\":true}", cmd);
		return;
	}
	json_escape(e, sizeof(e), err);
	emitf(r, "{\"ev\":\"reply\",\"cmd\":\"%s\",\"ok\":false,\"error\":\"%s\"}", cmd, e);
}

/* Change state and tell the dashboard. */
static void set_state(struct replay *r, enum replay_state s)
{
	r->state = s;
	emitf(r, "{\"ev\":\"state\",\"state\":\"%s\"}", state_names[s]);
}

/* Fill cfg with the defaults from docs/protocol.md (ticker QQQ, real-time speed). */
void replay_default_cfg(struct replay_cfg *cfg)
{
	static const uint8_t fpga_mac[6] = { 0x02, 0x00, 0x00, 0x4B, 0x55, 0x33 };

	memset(cfg, 0, sizeof(*cfg));
	memcpy(cfg->fpga.mac, fpga_mac, 6);
	cfg->fpga.ip = 0xC0A80A02U;		/* 192.168.10.2 */
	cfg->host_itch.ip = 0xC0A80A01U;	/* 192.168.10.1 */
	cfg->host_ouch.ip = 0xC0A80A01U;
	snprintf(cfg->ticker, sizeof(cfg->ticker), "QQQ");
	memcpy(cfg->session, "KINTEX0001", MOLD_SESSION_LEN);
	/* pack whatever is due when a packet leaves, like the real feed (capped by REPLAY_FPGA_KEEP_MAX) */
	cfg->max_msgs = 64;
	cfg->speed = 1.0;
	cfg->drain_ns = 20000;
	cfg->exchange_on = true;
	cfg->reset_on_start = true;
	cfg->itch_events_per_tick = 40;
}

/* Set up the engine; returns 0 or -1 when out of memory. */
int replay_init(struct replay *r, const struct replay_cfg *cfg, const struct replay_io *io,
		replay_emit_fn emit, void *emit_ctx)
{
	memset(r, 0, sizeof(*r));
	r->cfg = *cfg;
	r->io = *io;
	r->emit = emit;
	r->emit_ctx = emit_ctx;
	r->state = RP_EMPTY;
	r->c.lat_min_ns = UINT64_MAX;
	return ex_init(&r->ex, cfg->ticker);
}

/* Free the engine's memory. */
void replay_free(struct replay *r)
{
	itch_free(&r->buf);
	ex_free(&r->ex);
}

/* Send a UDP payload on a port; counts failures. */
static void send_udp(struct replay *r, int port, uint16_t sport, uint16_t dport,
		     const uint8_t *pay, uint16_t len)
{
	const struct wire_addr *src = port == REPLAY_PORT_ITCH ? &r->cfg.host_itch : &r->cfg.host_ouch;
	uint8_t frame[WIRE_MAX_FRAME];
	uint16_t flen = wire_udp_frame(frame, src, &r->cfg.fpga, sport, dport, pay, len, r->ip_id++);

	if (flen == 0 || r->io.tx(r->io.ctx, port, frame, flen) != 0)
		r->c.tx_fail++;
}

/* Send a control frame (CTRL_HELLO, CTRL_RESET, CTRL_TRADE) to the FPGA. */
void replay_ctrl(struct replay *r, uint8_t cmd, uint8_t arg)
{
	uint8_t pay[CTRL_LEN];

	ctrl_build(pay, cmd, arg);
	send_udp(r, REPLAY_PORT_OUCH, PORT_CTRL, PORT_CTRL, pay, CTRL_LEN);
	r->c.ctrl_tx++;
	if (cmd != CTRL_HELLO)
		emitf(r, "{\"ev\":\"ctrl\",\"cmd\":%u,\"arg\":%u}", cmd, arg);
}

/* Emit one ITCH record as an event (decoded fields for the common types). */
static void emit_itch(struct replay *r, const uint8_t *m, uint16_t len, bool injected)
{
	char extra[160] = "";
	uint8_t t = m[0];

	if ((t == 'A' || t == 'F' || t == 'P') && len >= 36)
		snprintf(extra, sizeof(extra), ",\"ref\":%" PRIu64 ",\"side\":\"%c\",\"shares\":%u,\"price\":%u",
			 ben(m + 11, 8), m[19], be32(m + 20), be32(m + 32));
	else if ((t == 'E' || t == 'X') && len >= 23)
		snprintf(extra, sizeof(extra), ",\"ref\":%" PRIu64 ",\"shares\":%u", ben(m + 11, 8),
			 be32(m + 19));
	else if (t == 'C' && len >= 36)
		snprintf(extra, sizeof(extra), ",\"ref\":%" PRIu64 ",\"shares\":%u,\"price\":%u",
			 ben(m + 11, 8), be32(m + 19), be32(m + 32));
	else if (t == 'D' && len >= 19)
		snprintf(extra, sizeof(extra), ",\"ref\":%" PRIu64, ben(m + 11, 8));
	else if (t == 'U' && len >= 35)
		snprintf(extra, sizeof(extra), ",\"ref\":%" PRIu64 ",\"new_ref\":%" PRIu64 ",\"shares\":%u,\"price\":%u",
			 ben(m + 11, 8), ben(m + 19, 8), be32(m + 27), be32(m + 31));
	else if (t == 'S' && len >= 12)
		snprintf(extra, sizeof(extra), ",\"event\":\"%c\"", m[11]);
	emitf(r, "{\"ev\":\"itch\",\"i\":%" PRIu64 ",\"inj\":%d,\"type\":\"%c\",\"ts\":%" PRIu64 "%s}",
	      r->rec, injected ? 1 : 0, t >= 0x20 && t < 0x7F ? t : '?', len >= 11 ? ben(m + 5, 6) : 0,
	      extra);
}

/* Emit an OUCH message (dir "rx" from the FPGA, "tx" to it). */
static void emit_ouch(struct replay *r, const char *dir, uint8_t type, uint32_t token,
		      uint8_t side, uint32_t qty, uint32_t price)
{
	emitf(r, "{\"ev\":\"ouch\",\"dir\":\"%s\",\"type\":\"%c\",\"token\":%u,\"side\":\"%c\","
	      "\"qty\":%u,\"price\":%u,\"ts\":%" PRIu64 ",\"pos\":%" PRId64 ",\"cash_px4\":%" PRId64 "}",
	      dir, type, token, side ? side : '-', qty, price, r->cur_ts, r->ex.st.position,
	      r->ex.st.cash_px4);
}

/* Send the finished MoldUDP64 packet on port 0 and advance the sequence number. */
static void send_mold(struct replay *r, const struct mold_pkt *p)
{
	if (p->count == 0)
		return;
	send_udp(r, REPLAY_PORT_ITCH, PORT_ITCH_SRC, PORT_ITCH_DST, p->buf, p->len);
	r->mold_seq += p->count;
	r->c.itch_pkts++;
	r->c.itch_bytes += p->len;
	r->last_itch_tx_ns = r->io.now_ns(r->io.ctx);
	r->lat_armed = true;
}

/* Say whether udp_mold_parser's pre-filter keeps a message (S, R, or our stock's). */
static bool fpga_keeps(const struct replay *r, const uint8_t *m, uint16_t len)
{
	/* a record too short to classify turns the FPGA's filter off: count it */
	if (len < 11 || m[0] == 'S' || m[0] == 'R')
		return true;
	return r->ex.locate_valid && be16(m + 1) == r->ex.locate;
}

/* Add a message to the packet, sending the packet first when it is full (bytes or kept messages). */
static void add_msg(struct replay *r, struct mold_pkt *p, const uint8_t *m, uint16_t len)
{
	bool keep = fpga_keeps(r, m, len);

	/* injections can land after the cap; they start a new packet like a full one */
	if ((keep && p->kept >= REPLAY_FPGA_KEEP_MAX) || !mold_add(p, m, len)) {
		send_mold(r, p);
		mold_begin(p, r->cfg.session, r->mold_seq);
		(void)mold_add(p, m, len);
	}
	if (keep)
		p->kept++;
}

/* Put the exchange's injections into the packet and queue its replies. */
static unsigned int take_actions(struct replay *r, struct mold_pkt *p)
{
	unsigned int n, i, replies = 0;
	const struct ex_action *a = ex_take_actions(&r->ex, &n);

	for (i = 0; i < n; i++) {
		if (a[i].kind == EX_INJECT) {
			add_msg(r, p, a[i].msg, a[i].len);
			r->c.injected++;
			emit_itch(r, a[i].msg, a[i].len, true);
		} else if (r->n_replies < REPLAY_MAX_REPLIES) {
			r->replies[r->n_replies++] = a[i];
			replies++;
		}
	}
	if (replies != 0)
		r->reply_at = r->io.now_ns(r->io.ctx) + r->cfg.drain_ns;
	return replies;
}

/* Send the queued OUCH replies, then hold the stream for one more drain period. */
static void send_replies(struct replay *r, uint64_t now)
{
	unsigned int i;

	for (i = 0; i < r->n_replies; i++) {
		const struct ex_action *a = &r->replies[i];

		send_udp(r, REPLAY_PORT_OUCH, PORT_OUCH_HOST, PORT_OUCH_FPGA, a->msg, a->len);
		r->c.ouch_tx++;
		emit_ouch(r, "tx", a->msg[0], a->token, a->side, a->qty, a->price);
	}
	r->n_replies = 0;
	r->hold_until = now + r->cfg.drain_ns;
}

/* Record the latency from the last ITCH packet to an OUCH request. */
static void record_latency(struct replay *r, uint64_t now)
{
	uint64_t d;

	if (!r->lat_armed || now < r->last_itch_tx_ns)
		return;
	d = now - r->last_itch_tx_ns;
	r->lat_armed = false;
	r->c.lat_samples++;
	r->c.lat_sum_ns += d;
	if (d < r->c.lat_min_ns)
		r->c.lat_min_ns = d;
	if (d > r->c.lat_max_ns)
		r->c.lat_max_ns = d;
}

/* Handle an OUCH request from the FPGA: log it and let the exchange answer. */
static void on_ouch(struct replay *r, const uint8_t *pay, uint16_t len)
{
	struct ouch_req rq;
	struct mold_pkt p;

	if (ouch_parse_req(pay, len, &rq) != 0) {
		r->c.rx_other++;
		return;
	}
	record_latency(r, r->io.now_ns(r->io.ctx));
	r->c.ouch_rx++;
	emit_ouch(r, "rx", rq.type, rq.token, rq.side, rq.qty, rq.price);
	if (!r->cfg.exchange_on)
		return;
	ex_on_request(&r->ex, &rq);
	mold_begin(&p, r->cfg.session, r->mold_seq);
	(void)take_actions(r, &p);
	send_mold(r, &p);
}

/* Emit a telemetry frame as an event (limited per tick). */
static void on_telem(struct replay *r, const uint8_t *pay, uint16_t len)
{
	struct telem t;

	if (telem_parse(pay, len, &t) != 0) {
		r->c.rx_other++;
		return;
	}
	r->c.telem_rx++;
	if (r->telem_budget == 0) {
		r->c.events_skipped++;
		return;
	}
	r->telem_budget--;
	emitf(r, "{\"ev\":\"telem\",\"seq\":%u,\"ts\":%" PRIu64 ",\"flags\":%u,\"fault\":%u,"
	      "\"state\":%u,\"bid\":%u,\"ask\":%u,\"spread\":%u,\"before\":%u,\"after\":%u,"
	      "\"pos\":%d,\"vol\":%u,\"drops\":%u,\"rx_bad\":%u}",
	      t.seq, t.ts, t.flags, t.fault, t.state, t.bid, t.ask, t.spread, t.before, t.after,
	      t.position, t.last_vol, t.drops, t.rx_bad);
}

/* Sort one frame received on port 1 by UDP destination port. */
static void on_frame(void *arg, const uint8_t *frame, uint16_t len)
{
	struct replay *r = arg;
	struct wire_udp u;

	if (wire_udp_parse(frame, len, &u) != 0 || u.src.ip != r->cfg.fpga.ip) {
		r->c.rx_other++;
		return;
	}
	if (u.dport == PORT_OUCH_HOST)
		on_ouch(r, u.payload, u.payload_len);
	else if (u.dport == PORT_TELEM)
		on_telem(r, u.payload, u.payload_len);
	else
		r->c.rx_other++;
}

/* Return the time a record with ITCH timestamp ts is due, starting the pacing clock if needed. */
static uint64_t due_ns(struct replay *r, uint64_t ts, uint64_t now)
{
	if (r->cfg.speed <= 0.0)
		return 0;
	if (!r->base_valid) {
		r->base_valid = true;
		/* with a start time the clock starts there: the early S and R go out at once */
		r->base_ts = ts < r->cfg.start_ts ? r->cfg.start_ts : ts;
		r->base_ns = now;
	}
	if (ts <= r->base_ts)
		return r->base_ns;
	return r->base_ns + (uint64_t)((double)(ts - r->base_ts) / r->cfg.speed);
}

/* Inject the synthetic opening cross before the first record at or after open_ts. */
static void maybe_open(struct replay *r, struct mold_pkt *p, const uint8_t *m, uint16_t len)
{
	uint8_t q[ITCH_CROSS_LEN];

	/* files without a Nasdaq opening cross (BX) never open the FPGA's trading window */
	if (r->cfg.open_ts == 0 || r->open_sent || !r->ex.locate_valid || len < 11 ||
	    ben(m + 5, 6) < r->cfg.open_ts)
		return;
	r->open_sent = true;
	itch_build_cross(q, r->ex.locate, r->cfg.open_ts, r->ex.stock, 'O');
	add_msg(r, p, q, ITCH_CROSS_LEN);
	r->c.injected++;
	emit_itch(r, q, ITCH_CROSS_LEN, true);
}

/* Show one record to the exchange and add it (after any injections) to the packet; returns replies queued. */
static unsigned int add_record(struct replay *r, struct mold_pkt *p, const uint8_t *m, uint16_t len)
{
	unsigned int replies = 0;

	if (len >= 11)
		r->cur_ts = ben(m + 5, 6);
	maybe_open(r, p, m, len);
	/* the exchange always follows the book (and the locate); it only acts on our orders */
	ex_on_record(&r->ex, m, len);
	if (r->cfg.exchange_on)
		replies = take_actions(r, p);
	add_msg(r, p, m, len);
	r->c.itch_msgs++;
	r->tick_msgs++;
	if (r->sample_budget > 0) {
		r->sample_budget--;
		emit_itch(r, m, len, false);
	}
	r->rec++;
	return replies;
}

/* Send the next packet of due records; ends the packet early when the exchange must answer.
 * Stops before a record that would not fit, so a full packet waits for the next --max-pps slot. */
static void send_next_packet(struct replay *r, uint64_t now)
{
	struct mold_pkt p;
	const uint8_t *m;
	uint16_t len;
	size_t off = r->off;

	mold_begin(&p, r->cfg.session, r->mold_seq);
	while (p.count < r->cfg.max_msgs && itch_next(&r->buf, &off, &m, &len)) {
		if (len >= 11 && due_ns(r, ben(m + 5, 6), now) > now)
			break;
		if (p.kept >= REPLAY_FPGA_KEEP_MAX && fpga_keeps(r, m, len))
			break;
		if (p.count != 0 && (size_t)p.len + 2U + len > MOLD_MAX_PAYLOAD)
			break;
		r->off = off;
		if (add_record(r, &p, m, len) != 0)
			break;
	}
	send_mold(r, &p);
	if (p.count != 0 && r->cfg.max_pps != 0)
		r->next_pkt_ns = now + 1000000000ULL / r->cfg.max_pps;
	if (r->off >= r->buf.size) {
		set_state(r, RP_DONE);
		replay_emit_stats(r);
	}
}

/* Emit stats and refill the per-tick event budgets when a tick has passed. */
static void tick(struct replay *r, uint64_t now)
{
	if (now < r->next_tick_ns)
		return;
	r->next_tick_ns = now + TICK_NS;
	replay_emit_stats(r);
	r->tick_msgs = 0;
	r->sample_budget = r->cfg.itch_events_per_tick;
	r->telem_budget = TELEM_PER_TICK;
}

/* Do one step of work: receive, answer, send the next packet when due, report stats. */
void replay_poll(struct replay *r)
{
	uint64_t now;

	r->io.rx(r->io.ctx, on_frame, r);
	now = r->io.now_ns(r->io.ctx);
	if (now >= r->next_hello_ns) {
		replay_ctrl(r, CTRL_HELLO, 0);
		r->next_hello_ns = now + HELLO_NS;
	}
	tick(r, now);
	if (r->n_replies != 0) {
		if (now >= r->reply_at)
			send_replies(r, now);
		return;
	}
	if (r->state == RP_RUNNING && now >= r->hold_until && now >= r->next_pkt_ns)
		send_next_packet(r, now);
}

/* Emit a stats event now. */
void replay_emit_stats(struct replay *r)
{
	const struct replay_counters *c = &r->c;
	const struct ex_stats *s = &r->ex.st;
	uint64_t lat_avg = c->lat_samples ? c->lat_sum_ns / c->lat_samples : 0;

	emitf(r, "{\"ev\":\"stats\",\"state\":\"%s\",\"rec\":%" PRIu64 ",\"records\":%" PRIu64
	      ",\"ts\":%" PRIu64 ",\"speed\":%g,\"tick_msgs\":%" PRIu64 ",\"itch_msgs\":%" PRIu64
	      ",\"itch_pkts\":%" PRIu64 ",\"itch_bytes\":%" PRIu64 ",\"injected\":%" PRIu64
	      ",\"ouch_rx\":%" PRIu64 ",\"ouch_tx\":%" PRIu64 ",\"telem_rx\":%" PRIu64
	      ",\"rx_other\":%" PRIu64 ",\"tx_fail\":%" PRIu64 ",\"skipped\":%" PRIu64
	      ",\"lat_n\":%" PRIu64 ",\"lat_min\":%" PRIu64 ",\"lat_avg\":%" PRIu64 ",\"lat_max\":%" PRIu64
	      ",\"enters\":%" PRIu64 ",\"cancels\":%" PRIu64 ",\"fills\":%" PRIu64
	      ",\"filled\":%" PRIu64 ",\"pos\":%" PRId64 ",\"cash_px4\":%" PRId64
	      ",\"exchange\":%d,\"max_pps\":%u,\"open_ts\":%" PRIu64 "}",
	      state_names[r->state], r->rec, r->buf.count, r->cur_ts, r->cfg.speed, r->tick_msgs,
	      c->itch_msgs, c->itch_pkts, c->itch_bytes, c->injected, c->ouch_rx, c->ouch_tx,
	      c->telem_rx, c->rx_other, c->tx_fail, c->events_skipped, c->lat_samples,
	      c->lat_samples ? c->lat_min_ns : 0, lat_avg, c->lat_max_ns, s->enters, s->cancels,
	      s->fills, s->filled_shares, s->position, s->cash_px4, r->cfg.exchange_on ? 1 : 0, r->cfg.max_pps, r->cfg.open_ts);
}

/* Emit load progress. */
static void on_progress(void *ctx, const struct itch_load_stats *st)
{
	struct replay *r = ctx;
	double frac = st->file_bytes ? (double)st->read_bytes / (double)st->file_bytes : 0.0;

	emitf(r, "{\"ev\":\"load\",\"progress\":%.4f,\"in_msgs\":%" PRIu64 ",\"out_msgs\":%" PRIu64 "}",
	      frac, st->in_msgs, st->out_msgs);
}

/* Return the timestamp of the first or last record of the buffer. */
static uint64_t edge_ts(const struct itch_buf *b, bool last)
{
	const uint8_t *m;
	uint16_t len;
	size_t off = 0;
	uint64_t ts = 0;

	while (itch_next(b, &off, &m, &len)) {
		if (len >= 11)
			ts = ben(m + 5, 6);
		if (!last && ts != 0)
			break;
	}
	return ts;
}

/* Pick the opening-cross time for a mid-day start: 5 minutes in, so the book fills first. */
static void default_open_at(struct replay *r)
{
	struct replay_cfg *cfg = &r->cfg;

	if (r->open_auto)
		cfg->open_ts = 0;
	r->open_auto = false;
	/* a start before 09:30 still sees the file's own opening cross */
	if (cfg->open_ts == 0 && cfg->start_ts > OPEN_0930_NS) {
		cfg->open_ts = cfg->start_ts + START_OPEN_DELAY_NS;
		r->open_auto = true;
	}
}

/* Load (and filter to the ticker) an ITCH file; returns 0 or -1 (an error event is emitted). */
int replay_load(struct replay *r, const char *path, const char *ticker)
{
	struct itch_load_opts o;
	struct itch_load_stats st;
	struct itch_buf b;
	char err[256], p[REPLAY_PATH_LEN];

	o.ticker = (ticker != NULL && ticker[0] != '\0') ? ticker : r->cfg.ticker;
	o.whole_market = r->cfg.whole_market;
	o.start_ts = r->cfg.start_ts;
	if (itch_load(path, &o, &b, &st, on_progress, r, err, sizeof(err)) != 0) {
		emit_reply(r, "load", err);
		return -1;
	}
	itch_free(&r->buf);
	r->buf = b;
	snprintf(r->path, sizeof(r->path), "%s", path);
	if (ticker != NULL && ticker[0] != '\0') {
		snprintf(r->cfg.ticker, sizeof(r->cfg.ticker), "%s", ticker);
		wire_stock(r->ex.stock, ticker);
	}
	r->off = 0;
	r->rec = 0;
	default_open_at(r);
	json_escape(p, sizeof(p), path);
	emitf(r, "{\"ev\":\"loaded\",\"path\":\"%s\",\"ticker\":\"%s\",\"records\":%" PRIu64
	      ",\"in_msgs\":%" PRIu64 ",\"locate\":%u,\"first_ts\":%" PRIu64 ",\"last_ts\":%" PRIu64
	      ",\"whole_market\":%s,\"start_ts\":%" PRIu64 ",\"pre_start\":%" PRIu64
	      ",\"open_ts\":%" PRIu64 "}",
	      p, r->cfg.ticker, b.count, st.in_msgs, st.locate, edge_ts(&b, false), edge_ts(&b, true),
	      r->cfg.whole_market ? "true" : "false", r->cfg.start_ts, st.pre_start, r->cfg.open_ts);
	emit_reply(r, "load", NULL);
	set_state(r, RP_READY);
	return 0;
}

/* Start the loaded file from the beginning (resets the FPGA first if configured). */
int replay_start(struct replay *r)
{
	uint64_t now = r->io.now_ns(r->io.ctx);

	if (r->state == RP_EMPTY)
		return -1;
	r->off = 0;
	r->rec = 0;
	r->mold_seq = 1;
	r->base_valid = false;
	r->n_replies = 0;
	r->open_sent = false;
	r->next_pkt_ns = 0;
	ex_reset(&r->ex, true);
	memset(&r->c, 0, sizeof(r->c));
	r->c.lat_min_ns = UINT64_MAX;
	replay_ctrl(r, CTRL_HELLO, 0);
	if (r->cfg.reset_on_start)
		replay_ctrl(r, CTRL_RESET, 0);
	/* the FPGA starts a new MoldUDP64 sequence after its reset */
	r->hold_until = now + RESET_HOLD_NS;
	set_state(r, RP_RUNNING);
	return 0;
}

/* Pause or resume the stream; the exchange keeps answering while paused. */
void replay_pause(struct replay *r, bool pause)
{
	if (pause && r->state == RP_RUNNING) {
		set_state(r, RP_PAUSED);
	} else if (!pause && r->state == RP_PAUSED) {
		r->base_valid = false;	/* restart the pacing clock at the next record */
		set_state(r, RP_RUNNING);
	}
}

/* Stop the stream and rewind to the start. */
void replay_stop(struct replay *r)
{
	if (r->state == RP_EMPTY)
		return;
	r->off = 0;
	r->rec = 0;
	set_state(r, RP_READY);
}

/* Change the replay speed (1.0 = real time, 0 = as fast as possible). */
void replay_set_speed(struct replay *r, double speed)
{
	r->cfg.speed = speed < 0.0 ? 0.0 : speed;
	r->base_valid = false;
}

/* Run a command that takes a number argument; returns 0 or -1, or 1 if cmd is not one. */
static int number_command(struct replay *r, const char *cmd, const char *line)
{
	double v = 0;
	bool has = json_get_num(line, "value", &v) || json_get_num(line, "on", &v);

	if (strcmp(cmd, "speed") != 0 && strcmp(cmd, "trade") != 0 && strcmp(cmd, "max_pps") != 0 && strcmp(cmd, "open_at") != 0 &&
	    strcmp(cmd, "exchange") != 0 && strcmp(cmd, "max_msgs") != 0)
		return 1;
	if (!has) {
		emit_reply(r, cmd, "missing \"value\"");
		return -1;
	}
	if (strcmp(cmd, "speed") == 0)
		replay_set_speed(r, v);
	else if (strcmp(cmd, "trade") == 0)
		replay_ctrl(r, CTRL_TRADE, v != 0.0 ? 1 : 0);
	else if (strcmp(cmd, "exchange") == 0)
		r->cfg.exchange_on = v != 0.0;
	else if (strcmp(cmd, "open_at") == 0) {
		r->cfg.open_ts = v > 0 ? (uint64_t)(v * 1e9) : 0;	/* seconds after midnight */
		r->open_auto = false;
	}
	else if (strcmp(cmd, "max_pps") == 0)
		r->cfg.max_pps = v > 0 ? (uint32_t)v : 0;
	else
		r->cfg.max_msgs = (v >= 1 && v <= 64) ? (uint16_t)v : r->cfg.max_msgs;
	emit_reply(r, cmd, NULL);
	return 0;
}

/* Run a number command, or report an unknown command; returns 0 or -1. */
static int simple_command(struct replay *r, const char *cmd, const char *line)
{
	int rc = number_command(r, cmd, line);

	if (rc == 1) {
		emit_reply(r, cmd, "unknown command");
		return -1;
	}
	return rc;
}

/* Take the optional "whole_market" (0/1) and "start_at" (seconds after midnight) of a load. */
static void load_options(struct replay *r, const char *line)
{
	double v;

	if (json_get_num(line, "whole_market", &v))
		r->cfg.whole_market = v != 0.0;
	if (json_get_num(line, "start_at", &v))
		r->cfg.start_ts = v > 0 ? (uint64_t)(v * 1e9) : 0;
}

/* Run one JSON command line (docs/protocol.md "Control API"); returns 0 or -1. */
int replay_command(struct replay *r, const char *line)
{
	char cmd[32], path[REPLAY_PATH_LEN], ticker[16] = "";

	if (!json_get_str(line, "cmd", cmd, sizeof(cmd))) {
		emit_reply(r, "?", "no \"cmd\"");
		return -1;
	}
	if (strcmp(cmd, "load") == 0) {
		if (!json_get_str(line, "path", path, sizeof(path))) {
			emit_reply(r, cmd, "missing \"path\"");
			return -1;
		}
		(void)json_get_str(line, "ticker", ticker, sizeof(ticker));
		load_options(r, line);
		return replay_load(r, path, ticker);
	}
	if (strcmp(cmd, "start") == 0) {
		int rc = replay_start(r);

		emit_reply(r, cmd, rc == 0 ? NULL : "no file loaded");
		return rc;
	}
	if (strcmp(cmd, "pause") == 0 || strcmp(cmd, "resume") == 0)
		replay_pause(r, cmd[0] == 'p');
	else if (strcmp(cmd, "stop") == 0)
		replay_stop(r);
	else if (strcmp(cmd, "reset") == 0)
		replay_ctrl(r, CTRL_RESET, 0);
	else if (strcmp(cmd, "hello") == 0)
		replay_ctrl(r, CTRL_HELLO, 0);
	else if (strcmp(cmd, "status") == 0)
		replay_emit_stats(r);
	else
		return simple_command(r, cmd, line);
	emit_reply(r, cmd, NULL);
	return 0;
}
