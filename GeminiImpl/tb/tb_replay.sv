`timescale 1ns / 1ps
/*
 * tb_replay: testbench replay source (handoff module list, row tb_replay).
 *
 * Drives ITCH messages, one per tlast, byte 0 in m_tdata[7:0], straight into
 * tracker_core's message input (itch_parser), honouring m_tready.
 *
 * Record sources (the caller picks one with the tasks below, called hierarchically):
 *   - open_file(path): a raw ITCH file of [BE16 length][message] records
 *   - push_record(bytes): a testbench queue of records (directed tests)
 * Messages injected by the OUCH model (our own adds, executions and deletes) have priority:
 * they are taken from the model between records, never in the middle of one.
 *
 * Handshake with tb_ouch_model (all ports, no hierarchical references between siblings):
 *   - Before a record is sent it is shown on obs_* for one cycle, then the replay waits
 *     OBS_GAP cycles so the model can react (inject a fill first, or raise hold_file).
 *   - While hold_file is high no new record is started; injected messages still flow.
 *   - inj_valid/inj_msg/inj_len present the model's next injected message; the replay
 *     pulses inj_take for one cycle to pop it, and counts finished ones in inj_done.
 * Timed injections: add_timed(ts, bytes) sends a message just before the first record whose
 * timestamp is >= ts (used for the synthetic Q 'O' in the real-data replay).
 * Every spread log record is written to a CSV when open_csv(path) was called.
 * rst zeroes rec_done and inj_done (the OUCH model's counters restart on rst too).
 *
 * All driving happens on the falling clock edge; handshakes are sampled on the rising edge.
 */

// Testbench-only behavioural code: the clocked driver is a sequential program that uses
// blocking assignments on its own queues, and its counters start at declaration values.
/* verilator lint_off BLKSEQ */
/* verilator lint_off PROCASSINIT */
module tb_replay
  import tracker_pkg::*;
#(
    parameter int MAXB    = 64,  // longest message carried on the obs/inj ports, bytes
    parameter int OBS_GAP = 3    // cycles between showing a record and sending it
) (
    input  logic              clk,
    input  logic              rst,
    // message stream into tracker_core
    output logic [63:0]       m_tdata,
    output logic [7:0]        m_tkeep,
    output logic              m_tlast,
    output logic              m_tvalid,
    input  logic              m_tready,
    // next record, shown to the OUCH model before it is sent
    output logic              obs_valid,
    output logic [8*MAXB-1:0] obs_msg,
    output int                obs_len,
    // injected messages from the OUCH model (priority)
    input  logic              inj_valid,
    input  logic [8*MAXB-1:0] inj_msg,
    input  int                inj_len,
    output logic              inj_take,
    output int                inj_done,
    input  logic              hold_file,
    // spread log records to write to the CSV
    input  log_rec_t          log_rec,
    input  logic              log_valid,
    // status
    output int                rec_done,  // records (file or queue) fully sent
    output logic              idle       // nothing queued, nothing being sent
);

  typedef byte unsigned bytes_t[$];

  // record sources
  int     fd_in = 0;          // open ITCH file, 0 = none
  bit     file_eof = 1'b0;
  byte unsigned q_bytes[$];   // testbench record queue, flattened
  int     q_lens[$];
  // timed injections, kept in ts order by the caller
  logic [47:0]  t_ts[$];
  byte unsigned t_bytes[$];
  int           t_lens[$];
  // CSV output
  int     fd_csv = 0;
  int     csv_rows = 0;
  // handshake seen at the last rising edge
  logic   hs;
  bit     busy = 1'b0;

  // ---------------------------------------------------------------------------
  // Tasks called by the top-level testbench
  // ---------------------------------------------------------------------------

  // Opens a raw ITCH record file as the record source.
  task automatic open_file(input string path);
    fd_in = $fopen(path, "rb");
    if (fd_in == 0) $fatal(1, "tb_replay: cannot open %s", path);
    file_eof = 1'b0;
  endtask

  // Appends one record to the testbench queue source.
  task automatic push_record(input bytes_t b);
    foreach (b[i]) q_bytes.push_back(b[i]);
    q_lens.push_back(b.size());
  endtask

  // Sends message b right before the first record with timestamp >= ts.
  task automatic add_timed(input logic [47:0] ts, input bytes_t b);
    t_ts.push_back(ts);
    foreach (b[i]) t_bytes.push_back(b[i]);
    t_lens.push_back(b.size());
  endtask

  // Opens the spread log CSV and writes its header.
  task automatic open_csv(input string path);
    fd_csv = $fopen(path, "w");
    if (fd_csv == 0) $fatal(1, "tb_replay: cannot open %s", path);
    $fdisplay(fd_csv, "ts_ns,both_sides,spread,shares_before,shares_after");
  endtask

  // Closes the CSV and returns how many rows were written.
  task automatic close_csv(output int rows);
    if (fd_csv != 0) $fclose(fd_csv);
    fd_csv = 0;
    rows = csv_rows;
  endtask

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  // Reads the next [BE16 length][message] record from the file; returns 0 at end of file.
  function automatic bit read_file_record(output bytes_t b);
    int hi, lo, len, c;
    b = {};
    hi = $fgetc(fd_in);
    lo = $fgetc(fd_in);
    if (hi < 0 || lo < 0) return 1'b0;
    len = (hi << 8) | lo;
    for (int i = 0; i < len; i++) begin
      c = $fgetc(fd_in);
      if (c < 0) return 1'b0;
      b.push_back(8'(c));
    end
    return 1'b1;
  endfunction

  // Pops the next record from the testbench queue.
  function automatic bytes_t pop_queue_record();
    bytes_t b;
    int len;
    len = q_lens.pop_front();
    for (int i = 0; i < len; i++) b.push_back(q_bytes.pop_front());
    return b;
  endfunction

  // Returns the ITCH timestamp (bytes 5..10) of a message, 0 if it is too short.
  function automatic logic [47:0] msg_ts(input bytes_t b);
    logic [47:0] ts;
    ts = '0;
    if (b.size() < 11) return ts;
    for (int i = 5; i <= 10; i++) ts = {ts[39:0], b[i]};
    return ts;
  endfunction

  // Packs a message into the flat obs/inj port format (byte i at bits [8i+7:8i]).
  function automatic logic [8*MAXB-1:0] pack(input bytes_t b);
    logic [8*MAXB-1:0] v;
    v = '0;
    foreach (b[i]) if (i < MAXB) v[8*i +: 8] = b[i];
    return v;
  endfunction

  // Unpacks a flat port message of len bytes.
  function automatic bytes_t unpack(input logic [8*MAXB-1:0] v, input int len);
    bytes_t b;
    for (int i = 0; i < len; i++) b.push_back(v[8*i +: 8]);
    return b;
  endfunction

  // Sends one message beat by beat; called and returns on a falling edge.
  task automatic send_msg(input bytes_t b);
    int nb;
    nb = (b.size() + 7) >> 3;
    for (int k = 0; k < nb; k++) begin
      m_tdata = '0;
      m_tkeep = '0;
      for (int i = 0; i < 8; i++) begin
        if (8 * k + i < b.size()) begin
          m_tdata[8*i +: 8] = b[8*k + i];
          m_tkeep[i]        = 1'b1;
        end
      end
      m_tlast  = (k == nb - 1);
      m_tvalid = 1'b1;
      @(negedge clk);
      while (!hs) @(negedge clk);
    end
    m_tvalid = 1'b0;
    m_tlast  = 1'b0;
  endtask

  // Sends every message the OUCH model has queued; called on a falling edge.
  task automatic drain_injections();
    bytes_t b;
    while (inj_valid) begin
      b = unpack(inj_msg, inj_len);
      inj_take = 1'b1;
      @(negedge clk);
      inj_take = 1'b0;
      send_msg(b);
      inj_done++;
    end
  endtask

  // Sends any timed injections due before a record with timestamp ts.
  task automatic send_timed(input logic [47:0] ts);
    bytes_t b;
    int len;
    while (t_ts.size() != 0 && t_ts[0] <= ts) begin
      void'(t_ts.pop_front());
      len = t_lens.pop_front();
      b = {};
      for (int i = 0; i < len; i++) b.push_back(t_bytes.pop_front());
      send_msg(b);
    end
  endtask

  // ---------------------------------------------------------------------------
  // Processes
  // ---------------------------------------------------------------------------

  // Samples the beat handshake on the rising edge for the falling-edge driver.
  always_ff @(posedge clk) hs <= m_tvalid && m_tready;

  // Writes every spread log record to the CSV.
  always @(posedge clk) begin
    if (log_valid && fd_csv != 0) begin
      $fdisplay(fd_csv, "%0d,%0d,%0d,%0d,%0d", log_rec.ts, log_rec.both_sides,
                log_rec.spread, log_rec.shares_before, log_rec.shares_after);
      csv_rows++;
    end
  end

  assign idle = !busy && !inj_valid && q_lens.size() == 0 && (fd_in == 0 || file_eof);

  // Main replay loop: injections first, then the next record from the file or queue.
  initial begin
    bytes_t rec;
    bit     have;
    m_tdata   = '0;
    m_tkeep   = '0;
    m_tlast   = 1'b0;
    m_tvalid  = 1'b0;
    obs_valid = 1'b0;
    obs_msg   = '0;
    obs_len   = 0;
    inj_take  = 1'b0;
    inj_done  = 0;
    rec_done  = 0;
    @(negedge clk);
    while (rst) @(negedge clk);
    forever begin
      // rst restarts the counters, matching the OUCH model, which also forgets everything.
      if (rst) begin
        rec_done = 0;
        inj_done = 0;
        @(negedge clk);
        continue;
      end
      drain_injections();
      if (hold_file) begin
        @(negedge clk);
        continue;
      end
      have = 1'b0;
      if (q_lens.size() != 0) begin
        rec  = pop_queue_record();
        have = 1'b1;
      end else if (fd_in != 0 && !file_eof) begin
        have = read_file_record(rec);
        if (!have) file_eof = 1'b1;
      end
      if (!have) begin
        @(negedge clk);
        continue;
      end
      busy = 1'b1;
      send_timed(msg_ts(rec));
      // Show the record to the OUCH model, give it OBS_GAP cycles, then send anything it
      // injected (and wait out any hold) before the record itself.
      obs_msg   = pack(rec);
      obs_len   = rec.size();
      obs_valid = 1'b1;
      @(negedge clk);
      obs_valid = 1'b0;
      repeat (OBS_GAP) @(negedge clk);
      while (inj_valid || hold_file) begin
        drain_injections();
        if (hold_file) @(negedge clk);
      end
      send_msg(rec);
      rec_done++;
      busy = 1'b0;
    end
  end

endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on BLKSEQ */
