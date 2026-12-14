library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

entity BRAM_streamer_data is
    generic (
        -- AXI Stream data width
        g_DWIDTH       : integer := 64;
        MEM_SIZE_BYTES : integer := 65536
    );
    port (
        -- gpio inputs (AXI clock domain, synchronized here)
        i_addr_limit : in std_logic_vector(31 downto 0); -- byte address of the last word
        -- inputs AXI
        i_axis_clk     : in std_logic;
        i_axis_aresetn : in std_logic;
        o_axis_tdata   : out std_logic_vector(g_DWIDTH - 1 downto 0);
        i_addr_reset   : in std_logic; -- restarts the timebase (same cycle in every channel)

        -- BRAM interface
        i_bram_din  : in std_logic_vector(g_DWIDTH - 1 downto 0);
        o_bram_clk  : out std_logic;
        o_bram_rst  : out std_logic;
        o_bram_en   : out std_logic;
        o_bram_we   : out std_logic_vector(g_DWIDTH/8 - 1 downto 0);
        o_bram_addr : out std_logic_vector(31 downto 0);
        o_bram_dout : out std_logic_vector(g_DWIDTH - 1 downto 0)
    );
end BRAM_streamer_data;

architecture Behavioral of BRAM_streamer_data is
    attribute X_INTERFACE_PARAMETER                : string;
    attribute X_INTERFACE_INFO                     : string;
    attribute X_INTERFACE_PARAMETER of o_bram_dout : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of o_bram_we   : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of o_bram_clk  : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of o_bram_rst  : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of o_bram_addr : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of o_bram_en   : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";
    attribute X_INTERFACE_PARAMETER of i_bram_din  : signal is "MASTER_TYPE BRAM_CTRL, MEM_WIDTH 64";

    attribute X_INTERFACE_INFO of o_bram_dout : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA DIN";
    attribute X_INTERFACE_INFO of o_bram_we   : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA WE";
    attribute X_INTERFACE_INFO of o_bram_clk  : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA CLK";
    attribute X_INTERFACE_INFO of o_bram_rst  : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA RST";
    attribute X_INTERFACE_INFO of o_bram_addr : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA ADDR";
    attribute X_INTERFACE_INFO of o_bram_en   : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA EN";
    attribute X_INTERFACE_INFO of i_bram_din  : signal is "xilinx.com:interface:bram:1.0 BRAM_DATA DOUT";

    constant c_BYTES       : integer := g_DWIDTH / 8;
    constant c_SHIFT       : integer := 3;            -- log2(c_BYTES) for the 64-bit memory
    constant c_WBITS       : integer := 32 - c_SHIFT; -- word index width
    constant c_TBITS       : integer := 64;           -- timebase width
    constant c_STABLE      : integer := 3;            -- cycles the synchronized limit has to stay unchanged
    constant c_APPLY_DELAY : integer := c_TBITS + 16; -- cycles from capture to load (> divider latency)

    -- timebase, identical in every channel (same clock, same reset)
    signal r_time : unsigned(c_TBITS - 1 downto 0) := (others => '0');

    -- address limit synchronizer (i_addr_limit comes from the AXI GPIO clock domain)
    signal r_lim_meta, r_lim_sync                 : std_logic_vector(31 downto 0) := (others => '0');
    attribute ASYNC_REG                           : string;
    attribute ASYNC_REG of r_lim_meta, r_lim_sync : signal is "TRUE";
    signal r_lim_prev                             : std_logic_vector(31 downto 0) := (others => '0');
    signal r_lim_cnt                              : integer range 0 to c_STABLE   := 0;
    signal r_lim_cur                              : std_logic_vector(31 downto 0) := (others => '0'); -- limit being applied

    -- word index, kept equal to r_time mod (r_last + 1)
    signal r_last : unsigned(c_WBITS - 1 downto 0) := (others => '0');
    signal r_word : unsigned(c_WBITS - 1 downto 0) := (others => '0');

    -- sequential divider: r_rem = r_num mod r_div, one bit per cycle
    signal r_busy     : std_logic                        := '0';
    signal r_num      : unsigned(c_TBITS - 1 downto 0)   := (others => '0');
    signal r_div      : unsigned(c_WBITS downto 0)       := (others => '0');
    signal r_rem      : unsigned(c_WBITS downto 0)       := (others => '0');
    signal r_bits     : integer range 0 to c_TBITS       := 0;
    signal r_wait     : integer range 0 to c_APPLY_DELAY := 0;
    signal r_new_last : unsigned(c_WBITS - 1 downto 0)   := (others => '0');

begin

    o_bram_dout <= (others => '0');
    o_bram_clk  <= i_axis_clk;
    o_bram_rst  <= not i_axis_aresetn;
    o_bram_we   <= (others => '0');
    o_bram_en   <= '1';
    o_bram_addr <= std_logic_vector(r_word) & (c_SHIFT - 1 downto 0 => '0');

    process (i_axis_clk)
        variable v_rem : unsigned(c_WBITS + 1 downto 0);
    begin
        if rising_edge(i_axis_clk) then
            o_axis_tdata <= i_bram_din;

            -- address limit: synchronized, and taken once it is stable (the bits of a GPIO write can
            -- cross on different cycles)
            r_lim_meta <= i_addr_limit;
            r_lim_sync <= r_lim_meta;
            r_lim_prev <= r_lim_sync;
            if r_lim_sync /= r_lim_prev then
                r_lim_cnt <= 0;
            elsif r_lim_cnt < c_STABLE then
                r_lim_cnt <= r_lim_cnt + 1;
            end if;

            if i_addr_reset = '1' then
                -- every channel restarts its timebase on the same cycle; r_time mod L = 0 for any L
                r_time    <= (others => '0');
                r_word    <= (others => '0');
                r_busy    <= '0';
                r_lim_cur <= (others => '0'); -- recomputed below, on the next cycles
                r_last    <= (others => '0');
            else
                r_time <= r_time + 1;

                -- next word, wrapping at the current waveform length
                if r_word >= r_last then
                    r_word <= (others => '0');
                else
                    r_word <= r_word + 1;
                end if;

                if r_lim_cnt = c_STABLE and r_lim_sync /= r_lim_cur then
                    -- new waveform length: compute (time at load) mod L, L = last word + 1. A limit
                    -- changed again while computing restarts the computation
                    r_lim_cur  <= r_lim_sync;
                    r_new_last <= unsigned(r_lim_sync(31 downto c_SHIFT));
                    r_div      <= resize(unsigned(r_lim_sync(31 downto c_SHIFT)), c_WBITS + 1) + 1;
                    r_num      <= r_time + c_APPLY_DELAY;
                    r_rem      <= (others => '0');
                    r_bits     <= c_TBITS;
                    r_wait     <= c_APPLY_DELAY - 1;
                    r_busy     <= '1';
                elsif r_busy = '1' then
                    -- restoring division, MSB first
                    if r_bits /= 0 then
                        v_rem := r_rem & r_num(c_TBITS - 1);
                        if v_rem >= ('0' & r_div) then
                            v_rem := v_rem - ('0' & r_div);
                        end if;
                        r_rem  <= v_rem(c_WBITS downto 0);
                        r_num  <= shift_left(r_num, 1);
                        r_bits <= r_bits - 1;
                    end if;
                    -- the load happens on the cycle on which r_time becomes the captured value
                    if r_wait = 1 then
                        r_word <= r_rem(c_WBITS - 1 downto 0);
                        r_last <= r_new_last;
                        r_busy <= '0';
                    else
                        r_wait <= r_wait - 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

end Behavioral;