-- DDR 寫入端：AXI4 寫入 Master（視差圖寫回 DDR）
--
--   start 時鎖定目的位址（byte，須 256 B 對齊）與 byte 數；word 數 = ceil(nbytes / 8)，每 word 64 bit = 8 個視差
--   資料來源：輸出 PingPong 的讀出端（FWFT）。src_valid = 1 表示有一個已封存的 bank，bank 內的 word 都已在 BRAM，
--     因此 W beat 可以連續送出；只有在 src_valid = 1 時才發 burst，W 階段 wvalid 不會中途撤回
--   每個 burst 長度 = BANK 個 word（最後一個可較短），與 PingPong 的 bank 一一對應；
--     起始位址 256 B 對齊且 BANK*8 整除 4096，因此不跨 4 KB 邊界
--   一次只有一個 burst：AW → W × blen → 等 B 回應，再發下一個
--   最後一個 word 只寫有效的 byte（WSTRB 依 nbytes mod 8）
--   BRESP 不是 OKAY 時 wr_err 拉高（黏住，start 時清除）
--   最後一個 burst 的 B 回應收到時 wr_done 拉高 1 clk；nbytes = 0 時 start 後下一個 clk 就 wr_done
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ddr_writer is
  generic (
    BANK : positive := 32           -- burst 長度（word），= 輸出 PingPong 一個 bank
  );
  port (
    clk       : in  std_logic;
    rst       : in  std_logic;
    start     : in  std_logic;
    base      : in  unsigned(31 downto 0);
    nbytes    : in  unsigned(22 downto 0);   -- 視差圖 byte 數 = W * H
    wr_done   : out std_logic;
    wr_err    : out std_logic;
    -- 輸出 PingPong 讀出端（FWFT）
    src_valid : in  std_logic;
    src_data  : in  std_logic_vector(63 downto 0);
    src_ready : out std_logic;
    -- 監控
    n_bursts  : out unsigned(31 downto 0);
    -- AXI4 寫入 Master
    m_awaddr  : out std_logic_vector(31 downto 0);
    m_awlen   : out std_logic_vector(7 downto 0);
    m_awsize  : out std_logic_vector(2 downto 0);
    m_awburst : out std_logic_vector(1 downto 0);
    m_awvalid : out std_logic;
    m_awready : in  std_logic;
    m_wdata   : out std_logic_vector(63 downto 0);
    m_wstrb   : out std_logic_vector(7 downto 0);
    m_wlast   : out std_logic;
    m_wvalid  : out std_logic;
    m_wready  : in  std_logic;
    m_bresp   : in  std_logic_vector(1 downto 0);
    m_bvalid  : in  std_logic;
    m_bready  : out std_logic
  );
end entity;

architecture rtl of ddr_writer is
  type state_t is (S_IDLE, S_ARB, S_ADDR, S_DATA, S_RESP);
  signal state : state_t := S_IDLE;

  signal addr      : unsigned(31 downto 0) := (others => '0');
  signal remain    : natural range 0 to 2**20 := 0;
  signal blen      : natural range 1 to BANK := 1;
  signal beat      : natural range 0 to BANK-1 := 0;
  signal final_b   : std_logic := '0';              -- 目前 burst 是最後一個
  signal last_strb : std_logic_vector(7 downto 0) := (others => '1');
  signal bursts    : unsigned(31 downto 0) := (others => '0');
  signal done_i    : std_logic := '0';
  signal err_i     : std_logic := '0';
  signal wfire     : std_logic;
  signal is_last   : std_logic;
begin
  assert (BANK * 8) <= 4096 and (4096 mod (BANK * 8)) = 0
    report "ddr_writer: BANK*8 must divide 4096" severity failure;

  m_awsize  <= "011";                      -- 8 byte / beat
  m_awburst <= "01";                       -- INCR
  m_awaddr  <= std_logic_vector(addr);
  m_awlen   <= std_logic_vector(to_unsigned(blen - 1, 8));
  m_awvalid <= '1' when state = S_ADDR else '0';

  is_last   <= '1' when beat = blen - 1 else '0';
  m_wvalid  <= src_valid when state = S_DATA else '0';
  m_wdata   <= src_data;
  m_wlast   <= is_last;
  m_wstrb   <= last_strb when final_b = '1' and is_last = '1' else (others => '1');
  wfire     <= src_valid and m_wready when state = S_DATA else '0';
  src_ready <= m_wready when state = S_DATA else '0';

  m_bready  <= '1' when state = S_RESP else '0';

  wr_done  <= done_i;
  wr_err   <= err_i;
  n_bursts <= bursts;

  process (clk)
    variable nw : natural range 0 to 2**20;
    variable r  : natural range 0 to 7;
    variable n  : natural range 0 to 2**20;
  begin
    if rising_edge(clk) then
      done_i <= '0';
      if rst = '1' then
        state <= S_IDLE;
        err_i <= '0';
      elsif start = '1' then
        nw := to_integer(nbytes(22 downto 3));
        r  := to_integer(nbytes(2 downto 0));
        if r /= 0 then nw := nw + 1; end if;
        for b in 0 to 7 loop                  -- 最後一個 word 的有效 byte
          if r = 0 or b < r then last_strb(b) <= '1'; else last_strb(b) <= '0'; end if;
        end loop;
        addr   <= base;
        remain <= nw;
        bursts <= (others => '0');
        err_i  <= '0';
        if nw = 0 then
          done_i <= '1';
          state  <= S_IDLE;
        else
          state <= S_ARB;
        end if;
      else
        case state is
          when S_IDLE => null;

          when S_ARB =>                          -- 等輸出 PingPong 封存一個 bank
            if src_valid = '1' then
              n := remain;
              if n > BANK then n := BANK; end if;
              blen <= n;
              beat <= 0;
              if remain = n then final_b <= '1'; else final_b <= '0'; end if;
              state <= S_ADDR;
            end if;

          when S_ADDR =>
            if m_awready = '1' then
              bursts <= bursts + 1;
              state  <= S_DATA;
            end if;

          when S_DATA =>
            if wfire = '1' then
              if is_last = '1' then
                state <= S_RESP;
              else
                beat <= beat + 1;
              end if;
            end if;

          when S_RESP =>
            if m_bvalid = '1' then
              if m_bresp /= "00" then err_i <= '1'; end if;
              addr   <= addr + to_unsigned(blen * 8, 32);
              remain <= remain - blen;
              if final_b = '1' then
                done_i <= '1';
                state  <= S_IDLE;
              else
                state <= S_ARB;
              end if;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
