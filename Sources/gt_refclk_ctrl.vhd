--  -------------------------------------------------------------------------------------------------
--  Copyright (C) 2025 Matías Rubén Bolaños Wagner
--  SPDX-License-Identifier: GPL-3.0-or-later
--  ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- --
-- Reference clock of the GT QPLLs and recovery of the GT when a QPLL loses lock.
--
-- Normally the QPLLs run from the dedicated MGT reference clock (g_REFCLKSEL: the quad that has the
-- clock pin uses GTREFCLK0x, the neighbouring quad receives it through the north/south routing).
-- When the external 10 MHz is locked (and has stayed locked for g_LOCK_STABLE_CYCLES) they switch to
-- GTGREFCLKx (QPLLxREFCLKSEL = 111), the fabric clock that follows the external reference. Losing
-- the external lock switches back at once. Every switch resets the whole GT so the QPLL locks again
-- on the new reference.
--
-- The GT wizard reset helper only clears gtwiz_reset_tx_done_out when the PLL loses lock and never
-- retries, so the outputs would stay inhibited. A falling TX done (after it was high) or a GT that
-- does not come up within g_RETRY_CYCLES also resets the GT, and the phase aligners run again.
--  -------------------------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

entity gt_refclk_ctrl is
    generic (
        g_LOCK_STABLE_CYCLES : natural := 2**24; -- ~168 ms at 100 MHz with the external lock steady
        g_RESET_CYCLES       : natural := 1024;  -- length of the GT reset pulse
        g_RETRY_CYCLES       : natural := 2**27; -- ~1.3 s at 100 MHz for the GT to come out of reset
        -- QPLLxREFCLKSEL of each quad (3 bits per quad, quad 0 in [2:0]) for the dedicated MGT clock:
        -- 001 GTREFCLK0 of the quad itself, 011 / 100 GTNORTHREFCLK0 / 1 (from the quad below),
        -- 101 / 110 GTSOUTHREFCLK0 / 1 (from the quad above). It has to match the path the router
        -- used for the shared clock, build_rates.tcl checks it after routing
        g_REFCLKSEL          : std_logic_vector(5 downto 0) := "001001"
    );
    port (
        i_clk        : in  std_logic; -- free-running (PS pl_clk0)
        i_ext_locked : in  std_logic; -- external 10 MHz locked (asynchronous)
        i_tx_done    : in  std_logic; -- gtwiz_reset_tx_done_out (asynchronous)
        o_ext_mode   : out std_logic; -- '1': QPLLs follow the external reference
        o_refclksel  : out std_logic_vector(5 downto 0); -- QPLL0REFCLKSEL / QPLL1REFCLKSEL of both quads
        o_gt_reset   : out std_logic  -- to gtwiz_reset_all_in
    );
end gt_refclk_ctrl;

architecture Behavioral of gt_refclk_ctrl is
    signal r_locked_meta, r_locked_sync : std_logic := '0';
    signal r_done_meta, r_done_sync     : std_logic := '0';
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of r_locked_meta, r_locked_sync, r_done_meta, r_done_sync : signal is "TRUE";

    signal r_stable_cnt : natural range 0 to g_LOCK_STABLE_CYCLES := 0;
    signal r_ext_mode   : std_logic := '0';
    signal r_reset_cnt  : natural range 0 to g_RESET_CYCLES := g_RESET_CYCLES; -- reset after configuration
    signal r_wait_cnt   : natural range 0 to g_RETRY_CYCLES := 0;
    signal r_low_seen   : std_logic := '0'; -- TX done was low since the last reset (the GT reacted to it)
    signal r_done_seen  : std_logic := '0'; -- and then high again: the GT is up
begin

    process (i_clk)
        variable v_want_ext : std_logic;
        variable v_reset    : boolean;
    begin
        if rising_edge(i_clk) then
            r_locked_meta <= i_ext_locked;
            r_locked_sync <= r_locked_meta;
            r_done_meta   <= i_tx_done;
            r_done_sync   <= r_done_meta;

            -- follow the external reference only once its lock has been steady for a while
            if r_locked_sync = '0' then
                r_stable_cnt <= 0;
            elsif r_stable_cnt < g_LOCK_STABLE_CYCLES then
                r_stable_cnt <= r_stable_cnt + 1;
            end if;
            if r_stable_cnt = g_LOCK_STABLE_CYCLES then
                v_want_ext := '1';
            else
                v_want_ext := '0';
            end if;

            v_reset := false;
            if v_want_ext /= r_ext_mode then
                r_ext_mode <= v_want_ext;  -- new reference: the QPLL has to lock again
                v_reset := true;
            elsif r_reset_cnt = 0 then
                if r_done_sync = '1' then
                    -- a TX done still high from before the reset is not the GT coming up
                    if r_low_seen = '1' then
                        r_done_seen <= '1';
                    end if;
                    r_wait_cnt <= 0;
                else
                    r_low_seen <= '1';
                    if r_done_seen = '1' then
                        v_reset := true;   -- QPLL lost lock: the reset helper does not retry
                    elsif r_wait_cnt = g_RETRY_CYCLES then
                        v_reset := true;   -- GT did not come up, try again
                    else
                        r_wait_cnt <= r_wait_cnt + 1;
                    end if;
                end if;
            end if;

            if v_reset then
                r_reset_cnt <= g_RESET_CYCLES;
                r_low_seen  <= '0';
                r_done_seen <= '0';
                r_wait_cnt  <= 0;
            elsif r_reset_cnt /= 0 then
                r_reset_cnt <= r_reset_cnt - 1;
            end if;
        end if;
    end process;

    o_ext_mode  <= r_ext_mode;
    o_refclksel <= "111111" when r_ext_mode = '1' else g_REFCLKSEL;
    o_gt_reset  <= '1' when r_reset_cnt /= 0 else '0';

end Behavioral;
