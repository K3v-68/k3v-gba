// sdram_pocket regression against a behavioural SDRAM model.
//
// Random ROM reads (channel 1), ROM-loader writes (channel 1) and EWRAM
// reads/writes (channel 2) run for long enough that auto-refresh lands after
// every kind of access. Checked:
//   - SDRAM protocol and datasheet timing (in sdram_model)
//   - read data on both channels against a shadow copy, including EWRAM
//     byte and halfword writes through the channel 2 byte enables
//
// SPDX-License-Identifier: GPL-3.0-or-later

`timescale 1ns/1ps

// DDR clock forwarder is irrelevant for the functional model
module altddio_out #(
    parameter extend_oe_disable = "", intended_device_family = "", invert_output = "",
    parameter lpm_hint = "", lpm_type = "", oe_reg = "", power_up_high = "", width = 1
) (
    input wire datain_h, datain_l, outclock, aclr, aset, oe, outclocken, sclr, sset,
    output wire dataout
);
    assign dataout = outclock;
endmodule

module tb_sdram_pocket;
    parameter int SEED       = 1;
    parameter int OPERATIONS = 20000;
    parameter int MAX_GAP    = 12;   // idle clocks between requests, 0..MAX_GAP

    localparam int EWRAM_DWORDS = 1024;          // exercised part of EWRAM
    localparam [24:0] EWRAM_BASE = 25'h0800000;  // DWORD address, as in core_top
    localparam int LOADER_WORDS = 256;
    localparam [24:0] LOADER_BASE = 25'h1400000; // WORD address in the backed half

    reg clk = 0;
    always #4.967 clk = ~clk;

    integer errors = 0;
    task automatic fail(input string msg);
        begin
            $display("ERROR @%0t: %s", $time, msg);
            errors = errors + 1;
        end
    endtask

    wire [12:0] dram_a;
    wire  [1:0] dram_ba;
    wire [15:0] dram_dq;
    wire  [1:0] dram_dqm;
    wire        dram_clk, dram_cke, dram_ras_n, dram_cas_n, dram_we_n;

    reg         reset = 1;
    reg         rd_req = 0;
    reg  [24:0] rd_addr = 0;
    wire [31:0] rd_data, rd_data_second;
    wire        rd_ready;
    reg         wr_req = 0;
    reg  [24:0] wr_addr = 0;
    reg  [15:0] wr_data = 0;
    reg         ch2_rd = 0, ch2_wr = 0;
    reg  [24:0] ch2_addr = 0;
    reg  [31:0] ch2_din = 0;
    reg   [3:0] ch2_be = 4'hf;
    wire [31:0] ch2_dout;
    wire        ch2_ready;
    wire        sdram_ready, wr_pending;

    sdram_pocket dut (
        .clk(clk), .clk_sdram(clk), .reset(reset),
        .rd_req(rd_req), .rd_addr(rd_addr), .rd_data(rd_data),
        .rd_data_second(rd_data_second), .rd_ready(rd_ready),
        .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data),
        .ch2_rd(ch2_rd), .ch2_wr(ch2_wr), .ch2_addr(ch2_addr), .ch2_din(ch2_din), .ch2_be(ch2_be),
        .ch2_dout(ch2_dout), .ch2_ready(ch2_ready),
        .sdram_ready(sdram_ready), .wr_pending(wr_pending),
        .dram_a(dram_a), .dram_ba(dram_ba), .dram_dq_pin(dram_dq), .dram_dqm(dram_dqm),
        .dram_clk(dram_clk), .dram_cke(dram_cke),
        .dram_ras_n(dram_ras_n), .dram_cas_n(dram_cas_n), .dram_we_n(dram_we_n)
    );

    sdram_model ram (
        .clk(clk), .a(dram_a), .ba(dram_ba), .dq(dram_dq), .dqm(dram_dqm),
        .ras_n(dram_ras_n), .cas_n(dram_cas_n), .we_n(dram_we_n)
    );

    // ---------------- shadow copies ----------------
    reg [31:0] ewram  [0:EWRAM_DWORDS-1];
    reg [15:0] loader [0:LOADER_WORDS-1];

    integer rng;
    integer refreshes = 0;
    always @(posedge clk)
        if ({dram_ras_n, dram_cas_n, dram_we_n} == 3'b001 && sdram_ready) refreshes <= refreshes + 1;

    task automatic idle(input integer n);
        begin
            repeat (n) @(posedge clk);
        end
    endtask

    function automatic [31:0] rom_dword(input [24:0] dword);
        rom_dword = {ram.rom_word({dword[23:0], 1'b1}), ram.rom_word({dword[23:0], 1'b0})};
    endfunction

    // Channel 1 read: 64 bits starting at an even DWORD address (as the ROM
    // prefetch issues them)
    task automatic rom_read(input [24:0] dword);
        reg [31:0] first;
        begin
            rd_addr <= dword; rd_req <= 1;
            @(posedge clk);
            rd_req <= 0;
            while (!rd_ready) @(posedge clk);
            first = rd_data;
            @(posedge clk);
            if (first !== rom_dword(dword))
                fail($sformatf("ROM read %h: first dword %h, want %h", dword, first, rom_dword(dword)));
            if (rd_data_second !== rom_dword(dword + 25'd1))
                fail($sformatf("ROM read %h: second dword %h, want %h", dword, rd_data_second, rom_dword(dword + 25'd1)));
        end
    endtask

    // Channel 1 write (ROM loader path), then wait until it left the latch
    task automatic loader_write(input integer index, input [15:0] data);
        begin
            wr_addr <= LOADER_BASE + index[24:0]; wr_data <= data; wr_req <= 1;
            @(posedge clk);
            wr_req <= 0;
            @(posedge clk);
            while (wr_pending) @(posedge clk);
            loader[index] = data;
        end
    endtask

    // Channel 1 read of the loader area
    task automatic loader_read(input integer index);
        reg [24:0] dword;
        reg [31:0] want;
        begin
            dword = (LOADER_BASE >> 1) + (index[24:0] >> 1);
            want  = {loader[index | 1], loader[index & ~1]};
            rd_addr <= dword; rd_req <= 1;
            @(posedge clk);
            rd_req <= 0;
            while (!rd_ready) @(posedge clk);
            // the burst starts at the requested dword and wraps inside its
            // 64-bit block, so the requested dword always arrives first
            if (rd_data !== want) fail($sformatf("loader read %0d: %h, want %h", index, rd_data, want));
        end
    endtask

    // Byte enables as gba_memorymux issues them: dword, halfword or byte
    function automatic [3:0] random_be(input integer pick);
        case (pick % 8)
            0:       random_be = 4'b0011;
            1:       random_be = 4'b1100;
            2:       random_be = 4'b0001;
            3:       random_be = 4'b0010;
            4:       random_be = 4'b0100;
            5:       random_be = 4'b1000;
            default: random_be = 4'b1111;
        endcase
    endfunction

    task automatic ewram_write(input integer index, input [31:0] data, input [3:0] be);
        integer b;
        begin
            ch2_addr <= EWRAM_BASE + index[24:0]; ch2_din <= data; ch2_be <= be; ch2_wr <= 1;
            @(posedge clk);
            ch2_wr <= 0;
            // the controller latches the enables with the request
            ch2_be <= 4'hx;
            while (!ch2_ready) @(posedge clk);
            for (b = 0; b < 4; b = b + 1)
                if (be[b]) ewram[index][b*8 +: 8] = data[b*8 +: 8];
        end
    endtask

    task automatic ewram_read(input integer index);
        begin
            ch2_addr <= EWRAM_BASE + index[24:0]; ch2_rd <= 1;
            @(posedge clk);
            ch2_rd <= 0;
            while (!ch2_ready) @(posedge clk);
            if (ch2_dout !== ewram[index])
                fail($sformatf("EWRAM read %0d: %h, want %h", index, ch2_dout, ewram[index]));
        end
    endtask

    integer i, op, index;
    initial begin
        rng = SEED;
        idle(8);
        reset <= 0;
        while (!sdram_ready) @(posedge clk);
        idle(4);

        // defined contents first
        for (i = 0; i < EWRAM_DWORDS; i = i + 1) ewram_write(i, $random(rng), 4'hf);
        for (i = 0; i < LOADER_WORDS; i = i + 1) loader_write(i, $random(rng));

        for (op = 0; op < OPERATIONS; op = op + 1) begin
            case ($urandom(rng) % 8)
                0, 1, 2: rom_read({$urandom(rng) % 25'h0400000, 1'b0});
                3, 4:    ewram_write($urandom(rng) % EWRAM_DWORDS, $random(rng), random_be($urandom(rng)));
                5, 6:    ewram_read($urandom(rng) % EWRAM_DWORDS);
                default: begin
                    index = $urandom(rng) % LOADER_WORDS;
                    if ($urandom(rng) % 2) loader_write(index, $random(rng));
                    else                   loader_read(index);
                end
            endcase
            if (MAX_GAP != 0) idle($urandom(rng) % (MAX_GAP + 1));
        end

        // final sweep
        for (i = 0; i < EWRAM_DWORDS; i = i + 1) ewram_read(i);
        for (i = 0; i < LOADER_WORDS; i = i + 2) loader_read(i);
        // let the last auto-precharge and one more refresh interval pass
        idle(2000);

        if (refreshes < 50) fail($sformatf("only %0d refreshes seen", refreshes));
        if (errors + ram.errors == 0)
            $display("PASS tb_sdram_pocket (%0d refreshes)", refreshes);
        else
            $display("FAIL tb_sdram_pocket: %0d data errors, %0d SDRAM protocol errors", errors, ram.errors);
        $finish;
    end

    initial begin
        #2000000000;
        $display("ERROR: timeout");
        $finish;
    end
endmodule
