-- pingpong_buf 單元測試
--   寫入端：只在 wr_free = 1 時寫一整個 burst（BANK 個 word，最後一個 burst 可能較短並帶 wr_last），burst 內隨機空拍
--   讀出端：隨機 rd_ready
--   檢查：讀出序列 = 0, 1, 2, ..., N-1（第一個 word 不重複、最後一個不遺失、順序正確），
--         並檢查 FWFT：rd_valid = 1 的那一拍 rd_data 必須已經是正確的值
--   跑兩張影像，中間用 clear 重設；N 故意不是 BANK 的倍數
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.env.all;

entity tb_pingpong is
  generic (
    BANK : positive := 16;
    N    : positive := 1000      -- 每張影像的 word 數
  );
end entity;

architecture sim of tb_pingpong is
  constant T : time := 10 ns;
  signal clk      : std_logic := '0';
  signal clear    : std_logic := '0';
  signal wr_free  : std_logic;
  signal wr_valid : std_logic := '0';
  signal wr_data  : std_logic_vector(63 downto 0) := (others => '0');
  signal wr_last  : std_logic := '0';
  signal rd_valid : std_logic;
  signal rd_data  : std_logic_vector(63 downto 0);
  signal rd_ready : std_logic := '0';
  signal banks_full : std_logic_vector(1 downto 0);

  signal frame_go   : natural := 0;    -- 寫入端開始第幾張
  signal frame_done : natural := 0;    -- 讀出端讀完第幾張
  signal errs       : natural := 0;
begin
  clk <= not clk after T / 2;

  dut : entity work.pingpong_buf
    generic map (BANK => BANK, WIDTH => 64)
    port map (clk, clear, wr_free, wr_valid, wr_data, wr_last, rd_valid, rd_data, rd_ready, banks_full);

  -- 寫入端：模擬 DDR 讀取 burst
  writer : process
    variable s1, s2 : positive := 3;
    variable rnd    : real;
    variable k, len : natural;
  begin
    for f in 1 to 2 loop
      wait until rising_edge(clk) and frame_go = f;
      k := 0;
      while k < N loop
        loop                                  -- 等有空的 bank
          wait until rising_edge(clk);
          exit when wr_free = '1';
        end loop;
        len := BANK;
        if N - k < BANK then len := N - k; end if;
        for i in 0 to len - 1 loop
          uniform(s1, s2, rnd);
          if rnd < 0.25 then                  -- burst 內隨機空拍（模擬 R channel 間隔）
            wr_valid <= '0';
            wait until rising_edge(clk);
          end if;
          wr_data  <= std_logic_vector(to_unsigned(f * 100000 + k, 64));
          wr_valid <= '1';
          if k = N - 1 then wr_last <= '1'; else wr_last <= '0'; end if;
          k := k + 1;
          wait until rising_edge(clk);
        end loop;
        wr_valid <= '0'; wr_last <= '0';
      end loop;
    end loop;
    wait;
  end process;

  -- 讀出端：隨機 back-pressure，逐 word 比對
  reader : process
    variable s1, s2 : positive := 9;
    variable rnd    : real;
    variable k      : natural;
    variable e      : natural := 0;
  begin
    for f in 1 to 2 loop
      clear <= '1';
      wait until rising_edge(clk);
      clear <= '0';
      frame_go <= f;
      k := 0;
      while k < N loop
        uniform(s1, s2, rnd);
        if rnd < 0.6 then rd_ready <= '1'; else rd_ready <= '0'; end if;
        wait until rising_edge(clk);
        if rd_valid = '1' and rd_ready = '1' then
          if to_integer(unsigned(rd_data)) /= f * 100000 + k then
            e := e + 1;
            if e <= 5 then
              report "MISMATCH frame " & integer'image(f) & " word " & integer'image(k) & " got "
                     & integer'image(to_integer(unsigned(rd_data)) - f * 100000) severity error;
            end if;
          end if;
          k := k + 1;
        end if;
      end loop;
      rd_ready <= '0';
      -- 讀完後不能再有資料
      for i in 1 to 50 loop
        wait until rising_edge(clk);
        if rd_valid = '1' then
          e := e + 1;
          report "extra word after frame " & integer'image(f) severity error;
          exit;
        end if;
      end loop;
      frame_done <= f;
    end loop;
    if e = 0 then
      report "tb_pingpong BANK=" & integer'image(BANK) & " PASS: 2 frames x " & integer'image(N) & " words";
    else
      report "tb_pingpong BANK=" & integer'image(BANK) & " FAIL: " & integer'image(e) & " errors" severity error;
    end if;
    finish;
  end process;
end architecture;
