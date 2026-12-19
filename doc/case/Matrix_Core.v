module Matrix_Core
#(
    parameter     i_width = 8,
    parameter     o_width = 32
) 
(
    input  wire                          clk,
    input  wire                          rst_n,

    input  wire                          in_valid,
    output wire                          in_ready,
    input  wire                          in_last,
    input  wire  signed [i_width-1:0]    a_in,
    input  wire  signed [i_width-1:0]    b_in,

    output reg                           out_valid,
    input  wire                          out_ready,
    output reg                           out_last,
    output reg   signed [i_width-1:0]    a_out,
    output reg   signed [i_width-1:0]    b_out,

    output reg                           acc_valid,
    input  wire                          acc_ready,
    output reg   signed [o_width-1:0]    acc_out           
);

reg signed [i_width*2-1:0] r_m;
reg signed [o_width-1  :0] w_acc;
reg signed [o_width-1  :0] reg_acc;

reg                        skip_out_valid;
reg         


assign pipe_ready = (~out_valid | out_ready) && (~acc_valid | acc_ready);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        pipe_a     <= 'b0;
        pipe_b     <= 'b0;
        pipe_valid <=  1'b0;
        pipe_last  <=  1'b0; 
    end else begin
        if ()
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        out_valid <= 1'b0;
        out_last  <= 1'b0;
        a_out     <= 'b0;
        b_out     <= 'b0;
    end else begin
        if (skip_valid && in_ready) begin
            a_out     <= pipe_a;
            b_out     <= pipe_b;  
            out_valid <= pipe_valid;
            out_last  <= pipe_last;
        end else if (out_ready) begin
            a_out     <=  'b0;
            b_out     <=  'b0;  
            out_valid <= 1'b0;
            out_last  <= 1'b0;
        end else begin
            a_out     <= pipe_a;
            b_out     <= pipe_b;
            out_valid <= pipe_valid;
            out_last  <= pipe_last;
        end
    end
end

always @(*) begin
    r_m   = pipe_a * pipe_b;
    w_acc = reg_acc + r_m;
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        acc_valid <= 1'b0;
        acc_out   <= 'b0;
        reg_acc   <= 'b0;
    end else begin
        if (in_valid && in_ready) begin
            if (in_last) begin
                acc_valid <= 1'b1;
                acc_out   <= w_acc;
                reg_acc   <=  'b0;
            end else begin
                acc_valid <= 1'b0;
                acc_out   <= 'b0;
                reg_acc <= w_acc;
            end
        end else if (acc_ready) begin
            acc_valid <= 1'b0;
            acc_out   <= 'b0;
        end else begin
            acc_valid <= acc_valid;
            acc_out   <= acc_out;
        end
    end
end

endmodule