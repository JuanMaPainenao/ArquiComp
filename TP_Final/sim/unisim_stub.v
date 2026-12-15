`timescale 1ns/1ps
// unisim_stub.v - Modelos simples de MMCME2_BASE y BUFG para simular tb_top con
// iverilog. No agregar a Vivado: ahí se usan las primitivas reales (unisims).

// Genera CLKOUT0 con período CLKIN1_PERIOD * CLKOUT0_DIVIDE_F / CLKFBOUT_MULT_F
// y sube LOCKED después de 100 ns. No modela jitter ni fase.
module MMCME2_BASE #(
    parameter real    CLKIN1_PERIOD    = 10.0,
    parameter integer DIVCLK_DIVIDE    = 1,
    parameter real    CLKFBOUT_MULT_F  = 8.0,
    parameter real    CLKOUT0_DIVIDE_F = 10.0
)(
    input  wire CLKIN1,
    input  wire CLKFBIN,
    input  wire RST,
    input  wire PWRDWN,
    output wire CLKFBOUT,
    output wire CLKFBOUTB,
    output reg  CLKOUT0 = 1'b0,
    output wire CLKOUT0B,
    output wire CLKOUT1,
    output wire CLKOUT1B,
    output wire CLKOUT2,
    output wire CLKOUT2B,
    output wire CLKOUT3,
    output wire CLKOUT3B,
    output wire CLKOUT4,
    output wire CLKOUT5,
    output wire CLKOUT6,
    output reg  LOCKED = 1'b0
);

    real half_period;

    initial begin
        half_period = CLKIN1_PERIOD * DIVCLK_DIVIDE * CLKOUT0_DIVIDE_F / CLKFBOUT_MULT_F / 2.0;
        #100;
        LOCKED = 1'b1;
    end

    always #(half_period) CLKOUT0 = ~CLKOUT0;

    // El lazo de realimentación no se usa en el modelo
    assign CLKFBOUT = CLKIN1;

endmodule

// Buffer global: en simulación es un cable
module BUFG (
    input  wire I,
    output wire O
);

    assign O = I;

endmodule
