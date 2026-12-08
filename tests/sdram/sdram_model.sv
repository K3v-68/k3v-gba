// Behavioural SDR SDRAM model for the sdram_pocket regression.
//
// Models what sdram_pocket uses: CAS latency 2, burst-4 sequential reads,
// single-location writes with DQM byte masking, auto-precharge and
// auto-refresh. Only the upper half of the address space (EWRAM, save state
// staging) is backed by storage; the ROM half reads back a function of the
// address.
//
// Protocol checks (fail the run): tRCD, tRP after a burst or auto-precharge,
// tRFC after AUTO REFRESH, tDAL after a write with auto-precharge, commands
// on a closed or already open bank, and write data driven while read data is
// still on the bus. Timing parameters are whole clocks at 9.93 ns for the
// AS4C32M16MS-6 / AS4C16M32MSA-6.
//
// SPDX-License-Identifier: GPL-3.0-or-later

`timescale 1ns/1ps

module sdram_model (
    input  wire        clk,
    input  wire [12:0] a,
    input  wire  [1:0] ba,
    inout  wire [15:0] dq,
    input  wire  [1:0] dqm,
    input  wire        ras_n,
    input  wire        cas_n,
    input  wire        we_n
);
    localparam int T_RCD = 2;   // 18 ns at 9.93 ns
    localparam int T_RP  = 2;   // 18 ns
    localparam int T_RFC = 10;  // 97.5 ns (AS4C32M16MS-6; the MSA needs 80 ns)
    localparam int T_DAL = 5;   // last data-in to next ACTIVE/REFRESH with auto-precharge

    // word address = {row[12:0], ba[1:0], col[9:0]} as sdram_pocket splits it
    reg [15:0] mem [0:(1<<24)-1];   // word addresses 0x1000000..0x1FFFFFF

    integer errors = 0;
    integer cycle  = 0;

    reg        row_open [0:3];
    reg [12:0] row_addr [0:3];
    integer    t_active [0:3];
    integer    t_closed [0:3];      // cycle from which the bank is precharged and usable
    integer    t_ready  = 0;        // refresh done

    // read pipeline: data for cycle N is driven after the edge of cycle N-1
    reg [15:0] rd_q    [0:7];
    reg        rd_v    [0:7];
    reg [15:0] dq_out;
    reg        dq_oe = 0;
    assign dq = dq_oe ? dq_out : 16'hZZZZ;

    wire [2:0] cmd = {ras_n, cas_n, we_n};
    integer i;
    reg [24:0] wa;

    function automatic [15:0] rom_word(input [24:0] waddr);
        rom_word = waddr[15:0] ^ {waddr[24:16], 7'h5A};
    endfunction

    function automatic [15:0] peek(input [24:0] waddr);
        peek = waddr[24] ? mem[waddr[23:0]] : rom_word(waddr);
    endfunction

    initial begin
        for (i = 0; i < 4; i = i + 1) begin
            row_open[i] = 0; t_active[i] = -100; t_closed[i] = 0;
        end
        for (i = 0; i < 8; i = i + 1) rd_v[i] = 0;
    end

    task automatic fail(input string msg);
        begin
            $display("SDRAM MODEL ERROR @%0t (cycle %0d): %s", $time, cycle, msg);
            errors = errors + 1;
        end
    endtask

    always @(posedge clk) begin
        cycle <= cycle + 1;

        // shift read pipeline
        dq_oe  <= rd_v[0];
        dq_out <= rd_q[0];
        for (i = 0; i < 7; i = i + 1) begin
            rd_v[i] <= rd_v[i+1];
            rd_q[i] <= rd_q[i+1];
        end
        rd_v[7] <= 0;

        case (cmd)
            3'b011: begin // ACTIVE
                if (row_open[ba]) fail("ACTIVE on an open bank");
                if (cycle < t_closed[ba]) fail("ACTIVE violates tRP / auto-precharge");
                if (cycle < t_ready) fail("ACTIVE violates tRFC");
                row_open[ba] <= 1;
                row_addr[ba] <= a;
                t_active[ba] <= cycle;
            end
            3'b101: begin // READ
                if (!row_open[ba]) fail("READ on a closed bank");
                if (cycle - t_active[ba] < T_RCD) fail("READ violates tRCD");
                if (!a[10]) fail("READ without auto-precharge is not used by the controller");
                wa = {row_addr[ba], ba, a[9:0]};
                // CL2: first word sampled by the controller two edges later
                for (i = 0; i < 4; i = i + 1) begin
                    rd_v[i] <= 1;
                    rd_q[i] <= peek({wa[24:2], wa[1:0] + i[1:0]});
                end
                row_open[ba] <= 0;
                t_closed[ba] <= cycle + 4 + T_RP;
            end
            3'b100: begin // WRITE
                if (!row_open[ba]) fail("WRITE on a closed bank");
                if (cycle - t_active[ba] < T_RCD) fail("WRITE violates tRCD");
                if (dq_oe || rd_v[0]) fail("WRITE while read data is on the bus");
                if (^dqm === 1'bx) fail("WRITE with DQM undefined");
                if (^dq === 1'bx) fail("WRITE data undefined");
                wa = {row_addr[ba], ba, a[9:0]};
                if (!wa[24]) fail("WRITE into the ROM half (not backed by storage in this model)");
                // DQM has zero latency on writes: a set bit keeps that byte
                if (!dqm[0]) mem[wa[23:0]][7:0]  <= dq[7:0];
                if (!dqm[1]) mem[wa[23:0]][15:8] <= dq[15:8];
                if (a[10]) begin
                    row_open[ba] <= 0;
                    t_closed[ba] <= cycle + T_DAL;
                end
            end
            3'b010: begin // PRECHARGE
                for (i = 0; i < 4; i = i + 1) row_open[i] <= 0;
            end
            3'b001: begin // AUTO REFRESH
                for (i = 0; i < 4; i = i + 1) begin
                    if (row_open[i]) fail("REFRESH with an open bank");
                    if (cycle < t_closed[i]) fail("REFRESH violates tRP");
                end
                if (cycle < t_ready) fail("REFRESH violates tRFC");
                t_ready <= cycle + T_RFC;
            end
            default: ;
        endcase
    end
endmodule
