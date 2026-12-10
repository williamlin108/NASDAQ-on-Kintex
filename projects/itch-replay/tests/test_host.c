/*
 * Unit tests for the host side without DPDK: wire formats (checked against the byte offsets
 * the FPGA's sfp2_rx.sv reads), ITCH file loading and ticker filtering, the exchange's fill
 * rules (same cases as fpga/tb/tb_ouch_model.sv), and the replay engine with a fake NIC.
 * Run: meson test -C build (or ./build/test-host).
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

#include "exchange.h"
#include "itch_file.h"
#include "jsonl.h"
#include "replay.h"
#include "wire.h"

static int checks, failures;

/* Record one check; prints the failing expression with its line. */
static void check(int ok, const char *what, int line)
{
	checks++;
	if (!ok) {
		failures++;
		printf("FAIL line %d: %s\n", line, what);
	}
}

#define CHECK(x) check((x) != 0, #x, __LINE__)

static const uint8_t QQQ[8] = { 'Q', 'Q', 'Q', ' ', ' ', ' ', ' ', ' ' };

/* Build an ITCH 'R' stock directory message (39 bytes) into out; returns its length. */
static uint16_t mk_r(uint8_t *out, uint16_t locate, const char *ticker)
{
	memset(out, 0, 39);
	out[0] = 'R';
	put_ben(out + 1, locate, 2);
	wire_stock(out + 11, ticker);
	return 39;
}

/* Build an ITCH 'S' system event message (12 bytes) into out; returns its length. */
static uint16_t mk_s(uint8_t *out, uint8_t code)
{
	memset(out, 0, 12);
	out[0] = 'S';
	out[11] = code;
	return 12;
}

/* Build an ITCH 'P' non-displayed trade (44 bytes); returns its length. */
static uint16_t mk_p(uint8_t *out, uint16_t locate, uint8_t side, uint32_t shares, uint32_t price)
{
	memset(out, 0, 44);
	out[0] = 'P';
	put_ben(out + 1, locate, 2);
	out[19] = side;
	put_ben(out + 20, shares, 4);
	memcpy(out + 24, QQQ, 8);
	put_ben(out + 32, price, 4);
	return 44;
}

/* Build an ITCH 'U' replace (35 bytes); returns its length. */
static uint16_t mk_u(uint8_t *out, uint16_t locate, uint64_t ref, uint64_t nref, uint32_t sh,
		     uint32_t px)
{
	memset(out, 0, 35);
	out[0] = 'U';
	put_ben(out + 1, locate, 2);
	put_ben(out + 11, ref, 8);
	put_ben(out + 19, nref, 8);
	put_ben(out + 27, sh, 4);
	put_ben(out + 31, px, 4);
	return 35;
}

/* Check the Ethernet/IPv4/UDP builder and parser, including checksums and padding. */
static void test_udp(void)
{
	struct wire_addr a = { { 1, 2, 3, 4, 5, 6 }, 0xC0A80A01U };
	struct wire_addr b = { { 0x02, 0, 0, 0x4B, 0x55, 0x33 }, 0xC0A80A02U };
	uint8_t pay[4] = { 'C', 1, 1, 0 }, f[WIRE_MAX_FRAME];
	uint16_t n = wire_udp_frame(f, &a, &b, 4003, 4003, pay, 4, 7);
	struct wire_udp u;

	CHECK(n == WIRE_MIN_FRAME);
	CHECK(wire_csum(f + 14, 20) == 0);
	CHECK(f[20] == 0x40);	/* DF */
	CHECK(wire_udp_parse(f, n, &u) == 0);
	CHECK(u.src.ip == a.ip && u.dst.ip == b.ip && u.dport == 4003 && u.payload_len == 4);
	CHECK(memcmp(u.dst.mac, b.mac, 6) == 0 && memcmp(u.src.mac, a.mac, 6) == 0);
	CHECK(memcmp(u.payload, pay, 4) == 0);
	f[12] = 0x86;
	CHECK(wire_udp_parse(f, n, &u) != 0);
}

/* Check MoldUDP64 packing: header, count, sequence, and the size limit. */
static void test_mold(void)
{
	struct mold_pkt p;
	uint8_t m[ITCH_ADD_LEN];
	int added = 0;

	mold_begin(&p, "KINTEX0001", 42);
	itch_build_add(m, 7, 1, 2, 'B', 100, QQQ, 2070000);
	while (mold_add(&p, m, ITCH_ADD_LEN))
		added++;
	CHECK(memcmp(p.buf, "KINTEX0001", 10) == 0);
	CHECK(ben(p.buf + 10, 8) == 42);
	CHECK(be16(p.buf + 18) == added && p.count == added);
	CHECK(p.len == MOLD_HDR_LEN + added * (2 + ITCH_ADD_LEN));
	CHECK(p.len <= MOLD_MAX_PAYLOAD && p.len + 2 + ITCH_ADD_LEN > MOLD_MAX_PAYLOAD);
	CHECK(be16(p.buf + 20) == ITCH_ADD_LEN && p.buf[22] == 'A');
}

/* Check OUCH messages at the offsets fpga/rtl/sfp2_rx.sv decodes. */
static void test_ouch(void)
{
	uint8_t m[OUCH_ACCEPTED_LEN];
	struct ouch_req rq;

	CHECK(ouch_build_enter(m, 5, 'B', 300, QQQ, 2070100) == 47);
	CHECK(ouch_parse_req(m, 47, &rq) == 0);
	CHECK(rq.type == 'O' && rq.token == 5 && rq.side == 'B' && rq.qty == 300 &&
	      rq.price == 2070100 && memcmp(rq.symbol, QQQ, 8) == 0);
	CHECK(ouch_parse_req(m, 46, &rq) != 0);
	CHECK(ouch_build_cancel(m, 5, 0) == 11);
	CHECK(ouch_parse_req(m, 11, &rq) == 0 && rq.type == 'X' && rq.token == 5);

	ouch_parse_req((ouch_build_enter(m, 9, 'S', 200, QQQ, 2071000), m), 47, &rq);
	CHECK(ouch_build_accepted(m, 123, &rq, 0xF000000000000001ULL) == 64);
	CHECK(m[0] == 'A' && be32(m + 9) == 9 && m[13] == 'S' && be32(m + 14) == 200);
	CHECK(be32(m + 30) == 2071000 && ben(m + 36, 8) == 0xF000000000000001ULL);
	CHECK(ouch_build_executed(m, 1, 9, 200, 2071000, 77) == 36);
	CHECK(m[0] == 'E' && be32(m + 9) == 9 && be32(m + 13) == 200 && be32(m + 21) == 2071000);
	CHECK(ouch_build_canceled(m, 1, 9, 150) == 20);
	CHECK(m[0] == 'C' && be32(m + 9) == 9 && be32(m + 13) == 150 && m[17] == 'U');
}

/* Check the telemetry and control layouts. */
static void test_telem_ctrl(void)
{
	uint8_t p[TELEM_LEN] = { 'T', 1 };
	struct telem t;

	put_ben(p + 2, 9, 4);
	put_ben(p + 6, 34200000000000ULL, 6);
	p[12] = 0x23;
	p[13] = 7;
	p[14] = 3;
	put_ben(p + 16, 2070000, 4);
	put_ben(p + 20, 2070100, 4);
	put_ben(p + 36, (uint32_t)-300, 4);
	put_ben(p + 46, 2, 2);
	CHECK(telem_parse(p, TELEM_LEN, &t) == 0);
	CHECK(t.seq == 9 && t.ts == 34200000000000ULL && t.flags == 0x23 && t.fault == 7);
	CHECK(t.state == 3 && t.bid == 2070000 && t.ask == 2070100 && t.position == -300);
	CHECK(t.rx_bad == 2);
	CHECK(telem_parse(p, TELEM_LEN - 1, &t) != 0);
	CHECK(ctrl_build(p, CTRL_TRADE, 1) == 4 && p[0] == 'C' && p[1] == 1 && p[2] == 3 && p[3] == 1);
}

/* Append one length-prefixed record to a growing byte array. */
static void rec(uint8_t *buf, size_t *n, const uint8_t *m, uint16_t len)
{
	put_ben(buf + *n, len, 2);
	memcpy(buf + *n + 2, m, len);
	*n += 2U + len;
}

/* Build a small two-stock file in memory; returns its length. */
static size_t mk_market(uint8_t *buf)
{
	uint8_t m[64];
	size_t n = 0;

	rec(buf, &n, m, mk_s(m, 'O'));
	rec(buf, &n, m, mk_r(m, 3, "AAPL"));
	rec(buf, &n, m, mk_r(m, 7, "QQQ"));
	rec(buf, &n, m, itch_build_add(m, 3, 10, 1, 'B', 100, QQQ, 1));
	rec(buf, &n, m, itch_build_add(m, 7, 11, 2, 'B', 100, QQQ, 2070000));
	rec(buf, &n, m, itch_build_delete(m, 3, 12, 1));
	rec(buf, &n, m, itch_build_delete(m, 7, 13, 2));
	rec(buf, &n, m, mk_s(m, 'C'));
	return n;
}

/* Check whole-market loading (locate still learnt) and the start time (S and R kept). */
static void test_file_options(const char *path, struct itch_load_opts *o)
{
	struct itch_load_stats st;
	struct itch_buf b;
	const uint8_t *m;
	uint16_t len;
	size_t off = 0;
	char err[256];

	o->whole_market = true;
	CHECK(itch_load(path, o, &b, &st, NULL, NULL, err, sizeof(err)) == 0);
	CHECK(b.count == 8 && st.found && st.locate == 7 && st.pre_start == 0);
	itch_free(&b);
	/* the sample's adds are at ITCH times 10 and 11, its deletes at 12 and 13 */
	o->start_ts = 12;
	CHECK(itch_load(path, o, &b, &st, NULL, NULL, err, sizeof(err)) == 0);
	CHECK(b.count == 6 && st.pre_start == 2 && st.found);
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'S');
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'R' && be16(m + 1) == 3);
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'R' && be16(m + 1) == 7);
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'D' && be16(m + 1) == 3);
	itch_free(&b);
	o->whole_market = false;
	CHECK(itch_load(path, o, &b, &st, NULL, NULL, err, sizeof(err)) == 0);
	CHECK(b.count == 4 && st.pre_start == 2);	/* S, R(QQQ), D(QQQ), S */
	itch_free(&b);
	o->start_ts = 0;
}

/* Check loading plain and gzip files, ticker filtering, and the not-found error. */
static void test_file(void)
{
	char plain[] = "/tmp/test_host_XXXXXX", gzp[64], err[256];
	uint8_t buf[1024];
	size_t n = mk_market(buf), off = 0;
	struct itch_load_opts o = { 0 };
	struct itch_load_stats st;
	struct itch_buf b;
	const uint8_t *m;
	uint16_t len;
	int fd = mkstemp(plain);
	gzFile gz;

	CHECK(fd >= 0 && write(fd, buf, n) == (ssize_t)n);
	close(fd);
	snprintf(gzp, sizeof(gzp), "%s.gz", plain);
	gz = gzopen(gzp, "wb");
	CHECK(gz != NULL && gzwrite(gz, buf, (unsigned int)n) == (int)n);
	gzclose(gz);

	CHECK(itch_load(plain, &o, &b, &st, NULL, NULL, err, sizeof(err)) == 0 && b.count == 8);
	itch_free(&b);
	o.ticker = "QQQ";
	CHECK(itch_load(gzp, &o, &b, &st, NULL, NULL, err, sizeof(err)) == 0);
	CHECK(b.count == 5 && st.in_msgs == 8 && st.found && st.locate == 7);
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'S');
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'R' && be16(m + 1) == 7);
	CHECK(itch_next(&b, &off, &m, &len) && m[0] == 'A' && be16(m + 1) == 7);
	itch_free(&b);
	test_file_options(gzp, &o);
	o.ticker = "MSFT";
	CHECK(itch_load(gzp, &o, &b, &st, NULL, NULL, err, sizeof(err)) != 0);
	CHECK(strstr(err, "not found") != NULL);
	o.whole_market = true;
	CHECK(itch_load(gzp, &o, &b, &st, NULL, NULL, err, sizeof(err)) != 0);
	unlink(plain);
	unlink(gzp);
}

/* Pop the exchange's actions and check their kinds and first message types. */
static void expect_actions(struct exchange *ex, const char *kinds, int line)
{
	unsigned int n, i;
	const struct ex_action *a = ex_take_actions(ex, &n);
	int ok = n == strlen(kinds) / 2;

	/* kinds is pairs: 'I'/'R' (inject/reply) + message type, e.g. "IARA" */
	for (i = 0; ok && i < n; i++)
		ok = (a[i].kind == (kinds[2 * i] == 'I' ? EX_INJECT : EX_REPLY)) &&
		     a[i].msg[0] == (uint8_t)kinds[2 * i + 1];
	check(ok, kinds, line);
}

#define EXPECT(ex, k) expect_actions((ex), (k), __LINE__)

/* Feed one record to the exchange. */
static void feed(struct exchange *ex, const uint8_t *m, uint16_t len)
{
	ex_on_record(ex, m, len);
}

/* Set up an exchange with locate 7 learned and two buy orders resting at 207.0000. */
static void setup_book(struct exchange *ex)
{
	uint8_t m[64];

	CHECK(ex_init(ex, "QQQ") == 0);
	feed(ex, m, mk_r(m, 7, "QQQ"));
	feed(ex, m, itch_build_add(m, 7, 100, 11, 'B', 100, QQQ, 2070000));
	feed(ex, m, itch_build_add(m, 7, 101, 12, 'B', 200, QQQ, 2070000));
	feed(ex, m, itch_build_add(m, 7, 102, 13, 'S', 300, QQQ, 2070500));
	EXPECT(ex, "");
}

/* Enter a buy (or sell) order for 50 shares at price; checks the Accepted and injected A. */
static void enter(struct exchange *ex, uint8_t side, uint32_t price)
{
	uint8_t m[64];
	struct ouch_req rq;
	unsigned int n;
	const struct ex_action *a;

	ouch_parse_req((ouch_build_enter(m, 1, side, 50, QQQ, price), m), 47, &rq);
	ex_on_request(ex, &rq);
	a = ex_take_actions(ex, &n);
	CHECK(n == 2 && a[0].kind == EX_INJECT && a[0].msg[0] == 'A' && a[1].msg[0] == 'A');
	CHECK(ben(a[0].msg + 11, 8) == EX_REF_BASE && ben(a[1].msg + 36, 8) == EX_REF_BASE);
	CHECK(be16(a[0].msg + 1) == 7 && be32(a[0].msg + 32) == price && a[0].msg[19] == side);
}

/* Queue exhaustion: executions ahead shrink the queue, the next one at our price fills us. */
static void test_fill_queue(void)
{
	struct exchange ex;
	uint8_t m[64];

	setup_book(&ex);
	enter(&ex, 'B', 2070000);
	feed(&ex, m, itch_build_add(m, 7, 103, 14, 'B', 400, QQQ, 2070000));	/* behind us */
	feed(&ex, m, itch_build_exec(m, 7, 104, 11, 100, 1));
	EXPECT(&ex, "");
	feed(&ex, m, itch_build_exec(m, 7, 105, 12, 150, 2));
	EXPECT(&ex, "");
	feed(&ex, m, itch_build_delete(m, 7, 106, 12));	/* rest of the queue ahead leaves */
	feed(&ex, m, itch_build_exec(m, 7, 107, 14, 10, 3));
	EXPECT(&ex, "IERE");
	CHECK(ex.st.fills == 1 && ex.st.position == 50 && ex.st.cash_px4 == -50LL * 2070000);
	feed(&ex, m, itch_build_exec(m, 7, 108, 14, 10, 4));
	EXPECT(&ex, "");	/* order is done */
	ex_free(&ex);
}

/* Price-through and crossing rules on both sides, and the 'P' and 'U' cases. */
static void test_fill_through_cross(void)
{
	struct exchange ex;
	uint8_t m[64];

	setup_book(&ex);
	enter(&ex, 'B', 2070100);		/* above the resting bids */
	feed(&ex, m, itch_build_exec(m, 7, 110, 11, 100, 1));	/* a lower bid traded first */
	EXPECT(&ex, "IERE");
	ex_free(&ex);

	setup_book(&ex);
	enter(&ex, 'S', 2070500);
	feed(&ex, m, itch_build_add(m, 7, 110, 20, 'B', 10, QQQ, 2070500));	/* crossing buy */
	EXPECT(&ex, "IERE");
	CHECK(ex.st.position == -50);
	ex_free(&ex);

	setup_book(&ex);
	enter(&ex, 'S', 2070500);
	feed(&ex, m, mk_p(m, 7, 'S', 10, 2070600));	/* hidden sell traded above our price */
	EXPECT(&ex, "IERE");
	ex_free(&ex);

	setup_book(&ex);
	enter(&ex, 'B', 2070000);
	feed(&ex, m, mk_u(m, 7, 13, 30, 300, 2070000));	/* ask replaced down onto our bid */
	EXPECT(&ex, "IERE");
	ex_free(&ex);
}

/* Cancel answers with the remaining shares; a cancel after a fill is ignored. */
static void test_cancel(void)
{
	struct exchange ex;
	struct ouch_req rq;
	uint8_t m[64];
	unsigned int n;
	const struct ex_action *a;

	setup_book(&ex);
	enter(&ex, 'B', 2070000);
	ouch_parse_req((ouch_build_cancel(m, 1, 0), m), 11, &rq);
	ex_on_request(&ex, &rq);
	a = ex_take_actions(&ex, &n);
	CHECK(n == 2 && a[0].msg[0] == 'D' && a[1].msg[0] == 'C' && be32(a[1].msg + 13) == 50);
	CHECK(ben(a[0].msg + 11, 8) == EX_REF_BASE);
	ex_on_request(&ex, &rq);
	EXPECT(&ex, "");
	CHECK(ex.st.cancels == 1 && ex.st.cancels_ignored == 1);
	ex_free(&ex);
}

/* The order table survives many inserts and deletes (growth and backward-shift deletion). */
static void test_book_stress(void)
{
	struct exchange ex;
	uint8_t m[64];
	uint64_t i;

	CHECK(ex_init(&ex, "QQQ") == 0);
	feed(&ex, m, mk_r(m, 7, "QQQ"));
	for (i = 1; i <= 200000; i++)
		feed(&ex, m, itch_build_add(m, 7, 1, i * 7919, 'B', 1, QQQ, (uint32_t)i));
	CHECK(ex.book.count == 200000);
	for (i = 1; i <= 200000; i += 2)
		feed(&ex, m, itch_build_delete(m, 7, 1, i * 7919));
	CHECK(ex.book.count == 100000);
	for (i = 2; i <= 200000; i += 2)
		feed(&ex, m, itch_build_exec(m, 7, 1, i * 7919, 1, 0));
	CHECK(ex.book.count == 0);
	ex_free(&ex);
}

/* A fake NIC: records sent frames, plays the FPGA by entering an order once. */
struct fake {
	uint64_t now;
	int port0_frames;
	int port1_frames;
	uint64_t next_seq;
	int seq_errors;
	int injected_a;
	int accepted;
	int ctrl;
	uint64_t accepted_at;
	uint64_t injected_at;
	int send_order_after;	/* ITCH records seen before the fake FPGA sends an order */
	int records_seen;
	bool order_sent;
	char last_event[1024];
	int events;
	unsigned int max_kept;	/* most S/R/locate-7 messages seen in one ITCH packet */
	unsigned int max_count;	/* most messages seen in one ITCH packet */
	uint64_t last_pkt_at;	/* fake time of the last ITCH packet */
	uint64_t min_gap;	/* smallest time between two ITCH packets (0 = fewer than two) */
};

/* Check a MoldUDP64 frame's sequence and note injected A messages. */
static void fake_port0(struct fake *f, const struct wire_udp *u)
{
	const uint8_t *p = u->payload;
	uint16_t cnt = be16(p + 18), i, off = MOLD_HDR_LEN;
	unsigned int kept = 0;

	if (f->next_seq != 0 && ben(p + 10, 8) != f->next_seq)
		f->seq_errors++;
	f->next_seq = ben(p + 10, 8) + cnt;
	for (i = 0; i < cnt; i++) {
		uint16_t len = be16(p + off);

		if (p[off + 2] == 'A' && ben(p + off + 2 + 11, 8) >= EX_REF_BASE) {
			f->injected_a++;
			f->injected_at = f->now;
		}
		if (p[off + 2] == 'S' || p[off + 2] == 'R' || be16(p + off + 3) == 7)
			kept++;
		f->records_seen++;
		off = (uint16_t)(off + 2U + len);
	}
	f->max_kept = kept > f->max_kept ? kept : f->max_kept;
	f->max_count = cnt > f->max_count ? cnt : f->max_count;
	if (f->last_pkt_at != 0 && (f->min_gap == 0 || f->now - f->last_pkt_at < f->min_gap))
		f->min_gap = f->now - f->last_pkt_at;
	f->last_pkt_at = f->now;
}

/* Fake transmit: inspect frames on both ports. */
static int fake_tx(void *ctx, int port, const uint8_t *frame, uint16_t len)
{
	struct fake *f = ctx;
	struct wire_udp u;

	if (wire_udp_parse(frame, len, &u) != 0)
		return -1;
	if (port == REPLAY_PORT_ITCH) {
		f->port0_frames++;
		fake_port0(f, &u);
	} else {
		f->port1_frames++;
		if (u.dport == PORT_OUCH_FPGA && u.payload[0] == 'A') {
			f->accepted++;
			f->accepted_at = f->now;
		}
		if (u.dport == PORT_CTRL)
			f->ctrl++;
	}
	return 0;
}

/* Fake receive: the "FPGA" sends one Enter Order after some records. */
static void fake_rx(void *ctx, replay_frame_fn on_frame, void *arg)
{
	struct fake *f = ctx;
	struct wire_addr host = { { 1, 2, 3, 4, 5, 6 }, 0xC0A80A01U };
	struct wire_addr fpga = { { 0x02, 0, 0, 0x4B, 0x55, 0x33 }, 0xC0A80A02U };
	uint8_t o[OUCH_ENTER_LEN], fr[WIRE_MAX_FRAME];
	uint16_t n;

	if (f->order_sent || f->records_seen < f->send_order_after)
		return;
	f->order_sent = true;
	ouch_build_enter(o, 1, 'B', 100, QQQ, 2070000);
	n = wire_udp_frame(fr, &fpga, &host, PORT_OUCH_FPGA, PORT_OUCH_HOST, o, OUCH_ENTER_LEN, 1);
	on_frame(arg, fr, n);
}

/* Fake clock: 1 microsecond passes per call. */
static uint64_t fake_now(void *ctx)
{
	struct fake *f = ctx;

	f->now += 1000;
	return f->now;
}

/* Keep the last event line. */
static void fake_emit(void *ctx, const char *line)
{
	struct fake *f = ctx;

	snprintf(f->last_event, sizeof(f->last_event), "%s", line);
	f->events++;
}

/* Write the bundled-style test market to a temp file; returns 0 or -1. */
static int write_market(char *path)
{
	uint8_t buf[1024];
	size_t n = mk_market(buf);
	int fd = mkstemp(path);
	int ok = fd >= 0 && write(fd, buf, n) == (ssize_t)n;

	if (fd >= 0)
		close(fd);
	return ok ? 0 : -1;
}

/* Write a whole-market burst: R for QQQ (7) and AAPL (3), then 40 deletes each, interleaved; returns 0 or -1. */
static int write_burst(char *path)
{
	static uint8_t buf[8192];
	uint8_t m[64];
	size_t n = 0;
	int fd, ok, i;

	rec(buf, &n, m, mk_r(m, 7, "QQQ"));
	rec(buf, &n, m, mk_r(m, 3, "AAPL"));
	for (i = 0; i < 40; i++) {
		rec(buf, &n, m, itch_build_delete(m, 7, 100, (uint64_t)i + 1));
		rec(buf, &n, m, itch_build_delete(m, 3, 100, (uint64_t)i + 1000));
	}
	fd = mkstemp(path);
	ok = fd >= 0 && write(fd, buf, n) == (ssize_t)n;
	if (fd >= 0)
		close(fd);
	return ok ? 0 : -1;
}

/* Packets never carry more than REPLAY_FPGA_KEEP_MAX messages the FPGA keeps, whatever --max-msgs says. */
static void test_keep_cap(void)
{
	char path[] = "/tmp/test_burst_XXXXXX";
	struct replay_io io = { 0 };
	struct replay_cfg cfg;
	struct fake f;
	struct replay r;
	int i;

	memset(&f, 0, sizeof(f));
	f.send_order_after = 1 << 30;	/* the fake FPGA never orders */
	io.ctx = &f;
	io.tx = fake_tx;
	io.rx = fake_rx;
	io.now_ns = fake_now;
	replay_default_cfg(&cfg);
	cfg.speed = 0;
	cfg.max_msgs = 64;
	cfg.whole_market = true;
	cfg.reset_on_start = false;
	CHECK(write_burst(path) == 0);
	CHECK(replay_init(&r, &cfg, &io, fake_emit, &f) == 0);
	CHECK(replay_load(&r, path, "QQQ") == 0 && r.buf.count == 82);
	CHECK(replay_start(&r) == 0);
	for (i = 0; i < 100000 && r.state == RP_RUNNING; i++)
		replay_poll(&r);
	CHECK(r.state == RP_DONE && r.c.itch_msgs == 82 && f.seq_errors == 0);
	CHECK(f.max_kept == REPLAY_FPGA_KEEP_MAX);	/* the cap is reached, never passed */
	CHECK(f.max_count > REPLAY_FPGA_KEEP_MAX);	/* other stocks still pack densely */
	replay_free(&r);
	unlink(path);
}

/* Write 200 other-stock adds after QQQ's R: over 1400 bytes, so packets fill by bytes; returns 0 or -1. */
static int write_other_burst(char *path)
{
	static uint8_t buf[16384];
	uint8_t m[64];
	size_t n = 0;
	int fd, ok, i;

	rec(buf, &n, m, mk_r(m, 7, "QQQ"));
	for (i = 0; i < 200; i++)
		rec(buf, &n, m, itch_build_add(m, 3, 100, (uint64_t)i + 1, 'B', 100, (const uint8_t *)"AAPL    ", 1000000));
	fd = mkstemp(path);
	ok = fd >= 0 && write(fd, buf, n) == (ssize_t)n;
	if (fd >= 0)
		close(fd);
	return ok ? 0 : -1;
}

/* Packets that fill by bytes still go out one per --max-pps slot (a whole-market burst once overran the TAP queue). */
static void test_byte_full_paced(void)
{
	char path[] = "/tmp/test_full_XXXXXX";
	struct replay_io io = { 0 };
	struct replay_cfg cfg;
	struct fake f;
	struct replay r;
	int i;

	memset(&f, 0, sizeof(f));
	f.send_order_after = 1 << 30;
	io.ctx = &f;
	io.tx = fake_tx;
	io.rx = fake_rx;
	io.now_ns = fake_now;
	replay_default_cfg(&cfg);
	cfg.speed = 0;
	cfg.max_msgs = 64;
	cfg.max_pps = 1000;
	cfg.whole_market = true;
	cfg.reset_on_start = false;
	CHECK(write_other_burst(path) == 0);
	CHECK(replay_init(&r, &cfg, &io, fake_emit, &f) == 0);
	CHECK(replay_load(&r, path, "QQQ") == 0 && r.buf.count == 201);
	CHECK(replay_start(&r) == 0);
	for (i = 0; i < 1000000 && r.state == RP_RUNNING; i++)
		replay_poll(&r);
	CHECK(r.state == RP_DONE && r.c.itch_msgs == 201 && f.seq_errors == 0 && r.c.tx_fail == 0);
	CHECK(r.c.itch_pkts >= 6);			/* 201 records of ~38 bytes need several packets */
	CHECK(f.min_gap >= 1000000ULL);		/* never two packets in one 1 ms slot */
	replay_free(&r);
	unlink(path);
}

/* The engine streams in order, injects our A before answering, and obeys commands. */
static void test_replay(void)
{
	char path[] = "/tmp/test_replay_XXXXXX", cmd[700];
	struct replay_io io = { 0 };
	struct replay_cfg cfg;
	struct fake f;
	struct replay r;
	int i;

	memset(&f, 0, sizeof(f));
	f.send_order_after = 3;
	io.ctx = &f;
	io.tx = fake_tx;
	io.rx = fake_rx;
	io.now_ns = fake_now;
	replay_default_cfg(&cfg);
	cfg.speed = 0;
	CHECK(write_market(path) == 0);
	CHECK(replay_init(&r, &cfg, &io, fake_emit, &f) == 0);
	CHECK(replay_command(&r, "{\"cmd\":\"start\"}") != 0);	/* nothing loaded */
	snprintf(cmd, sizeof(cmd), "{\"cmd\":\"load\",\"path\":\"%s\",\"ticker\":\"QQQ\"}", path);
	CHECK(replay_command(&r, cmd) == 0 && r.state == RP_READY && r.buf.count == 5);
	CHECK(replay_command(&r, "{\"cmd\":\"start\"}") == 0 && r.state == RP_RUNNING);
	for (i = 0; i < 100000 && r.state == RP_RUNNING; i++)
		replay_poll(&r);
	for (i = 0; i < 1000; i++)
		replay_poll(&r);
	CHECK(r.state == RP_DONE && r.c.itch_msgs == 5);
	CHECK(f.seq_errors == 0 && f.next_seq == 1 + 5 + 1);	/* records + injected A */
	CHECK(f.injected_a == 1 && f.accepted == 1);
	CHECK(f.accepted_at >= f.injected_at + cfg.drain_ns);
	CHECK(f.ctrl >= 2);	/* HELLO + RESET */
	CHECK(r.c.ouch_rx == 1 && r.c.ouch_tx == 1 && r.c.lat_samples == 1);
	CHECK(replay_command(&r, "{\"cmd\":\"speed\",\"value\":2.5}") == 0 && r.cfg.speed == 2.5);
	CHECK(replay_command(&r, "{\"cmd\":\"bogus\"}") != 0 && strstr(f.last_event, "unknown"));
	CHECK(replay_command(&r, "{\"cmd\":\"speed\"}") != 0);
	/* whole market from 10:00: only S and R are before then; trading opens at 10:05 */
	snprintf(cmd, sizeof(cmd), "{\"cmd\":\"load\",\"path\":\"%s\",\"ticker\":\"QQQ\","
		 "\"whole_market\":1,\"start_at\":36000}", path);
	CHECK(replay_command(&r, cmd) == 0 && r.buf.count == 4 && r.cfg.whole_market);
	CHECK(r.cfg.open_ts == 36300000000000ULL && r.open_auto);
	snprintf(cmd, sizeof(cmd), "{\"cmd\":\"load\",\"path\":\"%s\",\"ticker\":\"QQQ\","
		 "\"whole_market\":1,\"start_at\":0}", path);
	CHECK(replay_command(&r, cmd) == 0 && r.buf.count == 8 && r.cfg.open_ts == 0);
	replay_free(&r);
	unlink(path);
}

/* The JSON helpers read flat objects and escape strings. */
static void test_json(void)
{
	char s[64];
	double v;

	CHECK(json_get_str("{\"cmd\": \"load\", \"path\":\"/a/\\\"b\"}", "path", s, sizeof(s)));
	CHECK(strcmp(s, "/a/\"b") == 0);
	CHECK(json_get_num("{\"on\":true}", "on", &v) && v == 1);
	CHECK(json_get_num("{\"value\": 0.25}", "value", &v) && v == 0.25);
	CHECK(!json_get_num("{\"x\":1}", "value", &v));
	json_escape(s, sizeof(s), "a\"b\\c\n");
	CHECK(strcmp(s, "a\\\"b\\\\c\\u000a") == 0);
}

/* Run all tests and report. */
int main(void)
{
	test_udp();
	test_mold();
	test_ouch();
	test_telem_ctrl();
	test_file();
	test_fill_queue();
	test_fill_through_cross();
	test_cancel();
	test_book_stress();
	test_replay();
	test_keep_cap();
	test_byte_full_paced();
	test_json();
	printf("%s: %d checks, %d failed\n", failures ? "FAIL" : "PASS", checks, failures);
	return failures ? 1 : 0;
}
