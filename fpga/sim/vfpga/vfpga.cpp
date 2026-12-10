/*
 * vfpga: the FPGA design (fpga/rtl/main.sv, unchanged) running in Verilator, with its two
 * SFP ports bridged to Linux TAP interfaces, so itch-replay and the dashboard can be tested
 * with no NIC and no board. itch-replay reaches the TAPs through DPDK's net_af_packet.
 * Usage (needs CAP_NET_ADMIN to create the TAPs: run it through dpdk-run, or inside
 * "unshare -rn"):
 *   vfpga [--itch-if vfpga0] [--ouch-if vfpga1] [--itch-gap WORDS] [--quiet]
 * --itch-gap sets the idle XGMII words after each SFP 1 frame (default 2, line rate): the design has
 * no input FIFO, so ITCH frames must not arrive faster than the tracker digests them.
 * SFP 1 (port 0) takes frames written to the ITCH TAP; SFP 2 (port 1) takes and sends
 * frames on the OUCH TAP. Frames are framed as XGMII exactly like the 10GBASE-R IP does
 * (start, preamble, FCS, terminate, idle).
 */
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <vector>

#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include "Vmain.h"
#include "svdpi.h"
#include "verilated.h"

namespace {

constexpr int kPorts = 2;
constexpr int kPollEvery = 16;		/* cycles between non-blocking TAP reads when idle */
constexpr int kIdleWords = 2;		/* minimum inter-frame gap after the terminate word */
constexpr size_t kMaxFrame = 2048;

/* One SFP port: its TAP and the XGMII encoder/decoder state. */
struct Port {
	int fd = -1;
	const char *name = "";
	std::vector<uint8_t> rx_bytes;	/* frame being sent to the FPGA, as XGMII lanes */
	std::vector<uint8_t> rx_ctrl;
	size_t rx_pos = 0;
	int gap = 0;
	int gap_words = kIdleWords;	/* idle words after each frame */
	int poll = 0;
	bool tx_in_frame = false;
	std::vector<uint8_t> tx_buf;	/* frame being received from the FPGA */
	uint64_t frames_in = 0;
	uint64_t frames_out = 0;
	uint64_t bad_fcs = 0;
};

Port g_port[kPorts];
volatile sig_atomic_t g_quit = 0;
uint32_t g_crc_table[256];

/* Stop the simulation loop (SIGINT, SIGTERM). */
void on_signal(int)
{
	g_quit = 1;
}

/* Fill the reflected CRC-32 table (Ethernet FCS polynomial). */
void crc_init()
{
	for (uint32_t i = 0; i < 256; i++) {
		uint32_t c = i;

		for (int k = 0; k < 8; k++)
			c = (c & 1U) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
		g_crc_table[i] = c;
	}
}

/* Compute the Ethernet CRC-32 of a buffer. */
uint32_t crc32(const uint8_t *p, size_t n)
{
	uint32_t c = 0xFFFFFFFFU;

	while (n-- > 0)
		c = g_crc_table[(c ^ *p++) & 0xFFU] ^ (c >> 8);
	return ~c;
}

/* Create TAP interface name, set it up, and return its non-blocking fd (exits on failure). */
int tap_open(const char *name)
{
	struct ifreq ifr;
	int fd = open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC);
	int s;

	if (fd < 0) {
		perror("vfpga: open /dev/net/tun");
		exit(1);
	}
	memset(&ifr, 0, sizeof(ifr));
	ifr.ifr_flags = IFF_TAP | IFF_NO_PI;
	snprintf(ifr.ifr_name, IFNAMSIZ, "%s", name);
	if (ioctl(fd, TUNSETIFF, &ifr) != 0) {
		fprintf(stderr, "vfpga: cannot create TAP %s: %s (needs CAP_NET_ADMIN: run via "
			"dpdk-run, or inside unshare -rn)\n", name, strerror(errno));
		exit(1);
	}
	/* bring the interface up; NOARP keeps the kernel from adding ARP noise */
	s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	if (s < 0 || ioctl(s, SIOCGIFFLAGS, &ifr) != 0) {
		perror("vfpga: SIOCGIFFLAGS");
		exit(1);
	}
	ifr.ifr_flags |= IFF_UP | IFF_NOARP;
	if (ioctl(s, SIOCSIFFLAGS, &ifr) != 0) {
		perror("vfpga: SIOCSIFFLAGS");
		exit(1);
	}
	close(s);
	return fd;
}

/* Turn an Ethernet frame (no FCS) into XGMII lanes: start, preamble, data, FCS, terminate. */
void encode_frame(Port &p, const uint8_t *frame, size_t len)
{
	static const uint8_t pre[8] = { 0xFB, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0xD5 };
	std::vector<uint8_t> f(frame, frame + len);
	uint32_t fcs;

	if (f.size() < 60)
		f.resize(60, 0);
	fcs = crc32(f.data(), f.size());
	for (int i = 0; i < 4; i++)
		f.push_back((uint8_t)(fcs >> (8 * i)));
	p.rx_bytes.assign(pre, pre + 8);
	p.rx_ctrl.assign(8, 0);
	p.rx_ctrl[0] = 1;
	p.rx_bytes.insert(p.rx_bytes.end(), f.begin(), f.end());
	p.rx_ctrl.insert(p.rx_ctrl.end(), f.size(), 0);
	p.rx_bytes.push_back(0xFD);
	p.rx_ctrl.push_back(1);
	while (p.rx_bytes.size() % 8 != 0) {
		p.rx_bytes.push_back(0x07);
		p.rx_ctrl.push_back(1);
	}
	p.rx_pos = 0;
}

/* Try to read one frame from the TAP into the encoder; returns true if one was read. */
bool fetch_frame(Port &p)
{
	uint8_t buf[kMaxFrame];
	ssize_t n = read(p.fd, buf, sizeof(buf));

	if (n <= 0)
		return false;
	encode_frame(p, buf, (size_t)n);
	p.frames_in++;
	return true;
}

/* Produce the next XGMII word for the FPGA's receiver on one port. */
void next_rx_word(Port &p, uint64_t &d, uint8_t &c)
{
	d = 0x0707070707070707ULL;
	c = 0xFF;
	if (p.rx_pos >= p.rx_bytes.size()) {
		if (p.gap > 0) {
			p.gap--;
			return;
		}
		if (++p.poll < kPollEvery || p.fd < 0)
			return;
		p.poll = 0;
		if (!fetch_frame(p))
			return;
	}
	d = 0;
	c = 0;
	for (int k = 0; k < 8; k++) {
		d |= (uint64_t)p.rx_bytes[p.rx_pos + k] << (8 * k);
		c |= (uint8_t)(p.rx_ctrl[p.rx_pos + k] << k);
	}
	p.rx_pos += 8;
	if (p.rx_pos >= p.rx_bytes.size()) {
		p.gap = p.gap_words;
		p.poll = kPollEvery;	/* check for the next frame right after the gap */
	}
}

/* Finish a frame from the FPGA: check the FCS and write it (without FCS) to the TAP. */
void finish_tx_frame(Port &p)
{
	size_t n = p.tx_buf.size();
	uint32_t fcs;

	p.tx_in_frame = false;
	if (n < 64) {
		p.bad_fcs++;
		return;
	}
	fcs = (uint32_t)p.tx_buf[n - 4] | ((uint32_t)p.tx_buf[n - 3] << 8) |
	      ((uint32_t)p.tx_buf[n - 2] << 16) | ((uint32_t)p.tx_buf[n - 1] << 24);
	if (crc32(p.tx_buf.data(), n - 4) != fcs) {
		p.bad_fcs++;
		return;
	}
	if (write(p.fd, p.tx_buf.data(), n - 4) == (ssize_t)(n - 4))
		p.frames_out++;
}

/* Decode one XGMII word from the FPGA's transmitter on one port. */
void take_tx_word(Port &p, uint64_t d, uint8_t c)
{
	if (!p.tx_in_frame) {
		/* the frame builder always puts Start in lane 0, followed by the preamble */
		if ((c & 1U) && (d & 0xFFU) == 0xFB) {
			p.tx_in_frame = true;
			p.tx_buf.clear();
		}
		return;
	}
	for (int k = 0; k < 8; k++) {
		uint8_t b = (uint8_t)(d >> (8 * k));

		if (!((c >> k) & 1U)) {
			if (p.tx_buf.size() < kMaxFrame)
				p.tx_buf.push_back(b);
			continue;
		}
		if (b == 0xFD)
			finish_tx_frame(p);
		else
			p.tx_in_frame = false;	/* error or idle inside a frame: drop it */
		return;
	}
}

/* Print the per-port frame counters and the simulation speed. */
void print_stats(const Vmain &top, uint64_t cycles, double secs)
{
	fprintf(stderr, "vfpga: %.1f Mcycles (%.2f Mcycles/s) | SFP1 in %llu | SFP2 in %llu out %llu"
		" bad %llu | LED R%d G%d\n", (double)cycles / 1e6, (double)cycles / 1e6 / secs,
		(unsigned long long)g_port[0].frames_in, (unsigned long long)g_port[1].frames_in,
		(unsigned long long)g_port[1].frames_out, (unsigned long long)g_port[1].bad_fcs,
		top.GPIO_LED_R, top.GPIO_LED_G);
}

/* Seconds on the monotonic clock. */
double now_s()
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* Run the simulation until a signal, printing stats every two seconds unless quiet. */
void run(Vmain &top, VerilatedContext &ctx, bool quiet)
{
	double t0 = now_s(), next = t0 + 2.0;
	uint64_t steps = 0;

	while (!g_quit && !ctx.gotFinish()) {
		top.eval();
		if (!top.eventsPending())
			break;
		ctx.time(top.nextTimeSlot());
		/* two time slots (rise and fall) per 6.4 ns clock */
		if ((++steps & 0xFFFFU) == 0 && !quiet && now_s() >= next) {
			print_stats(top, steps / 2, now_s() - t0);
			next += 2.0;
		}
	}
	print_stats(top, steps / 2, now_s() - t0);
}

} // namespace

/* DPI: the next XGMII word the FPGA receives on port (0 = SFP 1, 1 = SFP 2). */
extern "C" void vfpga_rx_word(int port, long long *d, char *c)
{
	uint64_t dd;
	uint8_t cc;

	next_rx_word(g_port[port], dd, cc);
	*d = (long long)dd;
	*c = (char)cc;
}

/* DPI: one XGMII word the FPGA transmits on port. */
extern "C" void vfpga_tx_word(int port, long long d, char c)
{
	take_tx_word(g_port[port], (uint64_t)d, (uint8_t)c);
}

/* Parse arguments, open the TAPs, and run the design. */
int main(int argc, char **argv)
{
	const char *itch_if = "vfpga0", *ouch_if = "vfpga1";
	bool quiet = false;
	int itch_gap = kIdleWords;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--itch-if") && i + 1 < argc)
			itch_if = argv[++i];
		else if (!strcmp(argv[i], "--ouch-if") && i + 1 < argc)
			ouch_if = argv[++i];
		else if (!strcmp(argv[i], "--itch-gap") && i + 1 < argc)
			itch_gap = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--quiet"))
			quiet = true;
		else if (argv[i][0] != '+') {
			fprintf(stderr, "usage: vfpga [--itch-if NAME] [--ouch-if NAME] [--itch-gap WORDS] [--quiet]\n");
			return 2;
		}
	}
	crc_init();
	g_port[0].name = itch_if;
	g_port[0].fd = tap_open(itch_if);
	g_port[0].gap_words = itch_gap < kIdleWords ? kIdleWords : itch_gap;
	g_port[1].name = ouch_if;
	g_port[1].fd = tap_open(ouch_if);
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	fprintf(stderr, "vfpga: running; SFP 1 = %s, SFP 2 = %s (Ctrl+C to stop)\n", itch_if, ouch_if);

	VerilatedContext ctx;
	ctx.commandArgs(argc, argv);
	Vmain top{ &ctx };
	top.pcie_perstn_rst = 1;
	run(top, ctx, quiet);
	top.final();
	return 0;
}
